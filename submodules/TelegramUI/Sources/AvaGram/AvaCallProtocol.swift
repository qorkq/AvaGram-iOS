import CryptoKit
import Foundation

/// Only canonical unpadded base64url is accepted, including when a link was pasted by hand.
extension Data {
    var avaBase64: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(avaEncoded string: String) {
        let raw = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - raw.count % 4) % 4)
        guard let data = Data(base64Encoded: raw + padding), data.avaBase64 == string else { return nil }
        self = data
    }
}

enum AvaWire {
    static let defaultHost: String = {
        guard let local = Bundle.main.object(forInfoDictionaryKey: "AvaGramLocal") as? [String: Any],
              let domain = local["CallHost"] as? String, validHost(domain) else { return "calls.example.invalid" }
        return domain
    }()

    static let serverKey: Data? = {
        guard let local = Bundle.main.object(forInfoDictionaryKey: "AvaGramLocal") as? [String: Any],
              let key = local["CallServerKey"] as? String, let data = Data(avaEncoded: key),
              data.count == 32 else { return nil }
        return data
    }()

    static func validHost(_ domain: String) -> Bool {
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard domain.utf8.count <= 253, labels.count > 1, let tld = labels.last, tld.utf8.count >= 2,
              tld.utf8.allSatisfy({ (97 ... 122).contains($0) }) || tld.hasPrefix("xn--") else { return false }
        return labels.allSatisfy {
            (1 ... 63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-") &&
            $0.utf8.allSatisfy { (97 ... 122).contains($0) || (48 ... 57).contains($0) || $0 == 45 }
        }
    }

    /// Accept a bare DNS name or a copied HTTPS root. Credentials, ports
    /// other than HTTPS, deep links, IP literals and ambiguous URLs are rejected.
    static func normalizedHost(_ text: String) -> String? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 270, raw.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        raw = raw.lowercased()
        if raw.hasPrefix("https://") { raw.removeFirst(8) }
        if raw.hasSuffix("/") { raw.removeLast() }
        if raw.hasSuffix(":443") { raw.removeLast(4) }
        if raw.hasSuffix(".") { raw.removeLast() }
        return validHost(raw) ? raw : nil
    }

    // One AvaCall device serves all Telegram accounts on this iPhone.
    // Recompute every URL after a switch, including the relay allowlist.
    private static let preference = "AvaGram.AvaCall.server.v1"
    static var host: String {
        guard let value = UserDefaults.standard.string(forKey: preference), validHost(value) else { return defaultHost }
        return value
    }
    static func selectHost(_ value: String) {
        guard validHost(value) else { return }
        UserDefaults.standard.set(value, forKey: preference)
    }
    static var base: String { "https://" + host }
    static var signaling: URL { URL(string: "wss://" + host + "/v1/calls")! }
    static var enroll: URL { URL(string: base + "/v1/enroll")! }
    static var allowedRelays: Set<String> {
        let current = host
        return ["turn:\(current):3478?transport=udp", "turns:\(current):5349?transport=tcp"]
    }

    static func challenge() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).avaBase64 }
    }

    static func verifiedServer(_ packet: Packet, nonce: String, host: String, key: Data?) -> Bool {
        guard packet.kind == "server", packet.id == nonce, packet.peer == host, validHost(host),
              let key, let identity = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              Data(avaEncoded: nonce)?.count == 32, let encoded = packet.signature,
              let signature = Data(avaEncoded: encoded), signature.count == 64 else { return false }
        return identity.isValidSignature(signature, for: Data("AvaCall/server/1\n\(host)\n\(nonce)".utf8))
    }

    static func parse(_ raw: String, purpose: String) -> (String, String)? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = base + "/#" + purpose + "="
        if value.hasPrefix(prefix) { value.removeFirst(prefix.count) }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, (3 ... 24).contains(parts[0].utf8.count), parts[1].utf8.count == 43 else { return nil }
        let id = String(parts[0]), valuePart = String(parts[1])
        guard !id.hasPrefix("ring-"), id.range(of: #"^[a-z0-9][a-z0-9_-]{2,23}$"#, options: .regularExpression) != nil,
              Data(avaEncoded: valuePart)?.count == 32 else { return nil }
        return (id, valuePart)
    }

    struct Contact: Codable, Equatable {
        let id: String
        let key: String

        init(id: String, key: String) {
            self.id = id
            self.key = key
        }

        init?(link: String) {
            guard let (id, key) = AvaWire.parse(link, purpose: "contact") else { return nil }
            self.init(id: id, key: key)
        }

        var link: String { AvaWire.base + "/#contact=" + id + "." + key }
    }

    struct Device: Codable {
        let id: String
        let token: String
        let secret: Data
        var contacts: [String: Contact] = [:]
        var serverHost: String?

        init(id: String) {
            self.id = id
            self.token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).avaBase64 }
            self.secret = Curve25519.Signing.PrivateKey().rawRepresentation
        }

        var contact: Contact {
            get throws {
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret)
                return Contact(id: id, key: key.publicKey.rawRepresentation.avaBase64)
            }
        }

        func packet(kind: String, call: String, peer: Contact, video: Bool, sdp: String = "") throws -> Packet {
            let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: secret)
            let data = AvaWire.content(kind: kind, call: call, from: id, to: peer.id, video: video, sdp: sdp)
            let signature = try privateKey.signature(for: data).avaBase64
            return Packet(kind: kind, id: call, peer: peer.id, key: peer.key, video: video, sdp: sdp, signature: signature)
        }

        func check(_ packet: Packet, kind: String, peer: Contact) -> Bool {
            guard packet.kind == (kind == "dial" ? "incoming" : kind), peer.id == packet.peer, peer.key == packet.key,
                  let call = packet.id, UUID(uuidString: call)?.uuidString.lowercased() == call,
                  let raw = Data(avaEncoded: peer.key), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
                  let encoded = packet.signature, let signature = Data(avaEncoded: encoded), signature.count == 64 else { return false }
            let message = AvaWire.content(kind: kind, call: call, from: peer.id, to: id,
                                          video: packet.video ?? false, sdp: packet.sdp ?? "")
            return key.isValidSignature(signature, for: message)
        }

        func verification(call: String, peer: Contact) throws -> String {
            let keys = try [contact.key, peer.key].sorted().joined(separator: "\n")
            let hash = SHA256.hash(data: Data("AvaCall/1\n\(call)\n\(keys)".utf8))
            let prefix = hash.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let digits = String(format: "%08u", prefix % 100_000_000)
            return String(digits.prefix(4)) + " " + String(digits.suffix(4))
        }
    }

    struct Relay: Codable {
        let urls: [String]
        let username: String
        let credential: String

        var valid: Bool {
            !urls.isEmpty && urls.count <= 2 && Set(urls).isSubset(of: AvaWire.allowedRelays)
                && !username.isEmpty && !credential.isEmpty
        }
    }

    struct Packet: Codable {
        var kind: String
        var id: String?
        var peer: String?
        var key: String?
        var video: Bool?
        var sdp: String?
        var signature: String?
        var reason: String?
        var turn: Relay?
        var token: String?
        var pushAvailable: Bool?
        var alertsAvailable: Bool?
        var alertsEnabled: Bool?
    }

    static func content(kind: String, call: String, from: String, to: String, video: Bool, sdp: String) -> Data {
        Data(["AvaCall/1", kind, call, from, to, video ? "video" : "audio", sdp].joined(separator: "\n").utf8)
    }
}
