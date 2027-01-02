import CryptoKit
import Foundation

/// A signed data file may choose only values implemented by this build.
/// Never interpret text as code, URLs, credentials, permissions or archive policy.
public struct AvaLiveRules: Equatable, Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case quoteCharacters, quoteAuthorCharacters, quoteAuthorStyle, quoteCollapsed, quoteMediaIcons, quoteDivider
        case deletedOpacity, deletedSeparator, archiveBefore, archiveAfter
        case backgroundDownloads, downloadQueue, downloadTimeout, archiveRefreshMillis
        case reconnectCapSeconds, ringbackPauseMillis, ringbackTone, callAlertSeconds
        case sectionsOrder, refreshMinutes

        // The private publisher reads these same defaults and closed bounds.
        var range: (Int, ClosedRange<Int>) {
            switch self {
            case .quoteCharacters: return (200, 32 ... 480)
            case .quoteAuthorCharacters: return (80, 12 ... 80)
            case .quoteAuthorStyle: return (2, 0 ... 2)
            case .quoteCollapsed: return (0, 0 ... 1)
            case .quoteMediaIcons: return (1, 0 ... 1)
            case .quoteDivider: return (0, 0 ... 2)
            case .deletedOpacity: return (82, 65 ... 100)
            case .deletedSeparator: return (0, 0 ... 2)
            case .archiveBefore: return (32, 12 ... 96)
            case .archiveAfter: return (66, 24 ... 180)
            case .backgroundDownloads: return (2, 1 ... 2)
            case .downloadQueue: return (50, 12 ... 50)
            case .downloadTimeout: return (90, 45 ... 150)
            case .archiveRefreshMillis: return (300, 150 ... 750)
            case .reconnectCapSeconds: return (20, 10 ... 60)
            case .ringbackPauseMillis: return (2400, 1400 ... 4200)
            case .ringbackTone: return (0, 0 ... 2)
            case .callAlertSeconds: return (46, 40 ... 55)
            case .sectionsOrder: return (0, 0 ... 2)
            case .refreshMinutes: return (15, 5 ... 360)
            }
        }
    }

    /// An ordered menu is data, never a selector, URL or unbounded view tree.
    public struct Group: Decodable, Equatable, Sendable {
        public let title: String
        public let footer: String
        public let items: [Item]
    }

    public struct Item: Decodable, Equatable, Sendable {
        public let action: String
        public let title: String
        public let detail: String
        public let key: String?
        public let choices: [Int]?
        public let values: [String: Int]?

        public var field: Key? { key.flatMap(Key.init(rawValue:)) }
        public var preset: [Key: Int] {
            var result: [Key: Int] = [:]
            for (name, value) in values ?? [:] {
                if let field = Key(rawValue: name) { result[field] = value }
            }
            return result
        }
    }

    private static func clean(_ text: String, _ limit: Int) -> Bool {
        text.count <= limit && text.utf8.count <= limit * 4 &&
            text.rangeOfCharacter(from: .controlCharacters) == nil &&
            text.unicodeScalars.allSatisfy { ![0x202a, 0x202b, 0x202c, 0x202d, 0x202e, 0x2066, 0x2067, 0x2068, 0x2069].contains($0.value) }
    }

    static func valid(_ groups: [Group]) -> Bool {
        guard groups.count <= 5, groups.reduce(0, { $0 + $1.items.count }) <= 26 else { return false }
        for group in groups {
            guard clean(group.title, 44), !group.title.isEmpty, clean(group.footer, 180),
                  (1 ... 9).contains(group.items.count) else { return false }
            for item in group.items {
                guard clean(item.title, 54), !item.title.isEmpty, clean(item.detail, item.action == "guide" ? 420 : 120) else { return false }
                switch item.action {
                case "control":
                    guard let key = item.field, key != .refreshMinutes, let choices = item.choices,
                          (2 ... 6).contains(choices.count), Set(choices).count == choices.count,
                          choices.allSatisfy({ key.range.1.contains($0) }), item.values == nil else { return false }
                case "preset":
                    guard let values = item.values, (1 ... 6).contains(values.count), values.count == item.preset.count,
                          item.preset.allSatisfy({ $0.key != .refreshMinutes && $0.key.range.1.contains($0.value) }),
                          item.key == nil, item.choices == nil else { return false }
                case "guide", "archive", "downloads", "exceptions", "storage", "privacy", "ghost", "server", "updates":
                    guard item.key == nil, item.choices == nil, item.values == nil else { return false }
                default: return false
                }
            }
        }
        return true
    }

    private struct Envelope: Decodable { let payload: Data; let signature: Data }
    private struct Signed: Decodable {
        let schema, revision, minimumBuild, maximumBuild: Int
        let issuedAt, expiresAt: Int64
        let settings: [String: Int]
        let note: String
        let groups: [Group]?
    }

    public static let byteLimit = 16384
    public static let builtIn = AvaLiveRules()
    public let revision: Int
    public let note: String
    public let expiresAt: Int64
    public let groups: [Group]
    private let settings: [Key: Int]
    private init(revision: Int = 0, note: String = "", expiresAt: Int64 = 0, settings: [Key: Int] = [:], groups: [Group] = []) {
        self.revision = revision
        self.note = note
        self.expiresAt = expiresAt
        self.settings = settings
        self.groups = groups
    }

    public subscript(_ key: Key) -> Int { settings[key] ?? key.range.0 }

    fileprivate func applying(_ choices: [Key: Int]) -> AvaLiveRules {
        guard !choices.isEmpty else { return self }
        return AvaLiveRules(revision: revision, note: note, expiresAt: expiresAt,
                            settings: settings.merging(choices) { _, local in local }, groups: groups)
    }

    static func verify(_ data: Data, key: Data, build: Int, now: Int64, allowExpired: Bool = false) -> AvaLiveRules? {
        guard data.count <= byteLimit, key.count == 32, build > 0,
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.signature.count == 64,
              verifier.isValidSignature(envelope.signature, for: Data("AvaGram/rules/v1\n".utf8) + envelope.payload),
              let body = try? JSONDecoder().decode(Signed.self, from: envelope.payload),
              body.schema == 1, (1 ... 2_147_483_647).contains(body.revision),
              body.minimumBuild > 0, body.minimumBuild <= build, build <= body.maximumBuild,
              body.issuedAt > 0, body.issuedAt <= now + 300, body.expiresAt > body.issuedAt,
              body.expiresAt - body.issuedAt <= 180 * 86400, allowExpired || body.expiresAt > now,
              clean(body.note, 200), valid(body.groups ?? []),
              body.settings.count <= 96 else { return nil }
        var values: [Key: Int] = [:]
        for (name, value) in body.settings {
            // A newer build may have added an option. Never infer its meaning.
            guard let field = Key(rawValue: name) else { continue }
            guard field.range.1.contains(value) else { return nil }
            values[field] = value
        }
        return AvaLiveRules(revision: body.revision, note: body.note, expiresAt: body.expiresAt, settings: values, groups: body.groups ?? [])
    }

    public static var current: AvaLiveRules { AvaRuleStore.shared.current }
}

/// The signed envelope is the on-disk high-water mark, including while disabled
/// or expired. A rollback is published as a new, higher revision.
public final class AvaRuleStore: @unchecked Sendable {
    public static let shared: AvaRuleStore = {
        let local = Bundle.main.object(forInfoDictionaryKey: "AvaGramLocal") as? [String: Any]
        let key = (local?["RulesPublicKey"] as? String).flatMap { Data(base64Encoded: $0) }
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        return AvaRuleStore(key: key, build: build, defaults: .standard)
    }()

    public enum Acceptance: Equatable { case updated, unchanged, rejected }
    private let lock = NSLock()
    private let key: Data?
    private let build: Int
    private let defaults: UserDefaults
    private let cacheKey: String
    private let clock: () -> Int64
    private var accepted: AvaLiveRules = .builtIn
    private var effective: AvaLiveRules = .builtIn
    private var overrides: [AvaLiveRules.Key: Int] = [:]
    private var cached: Data?
    private var optedOut: Bool
    private static let disabled = "AvaGram.rules.v1.disabled"

    init(key: Data?, build: Int, defaults: UserDefaults, clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.key = key
        self.build = build
        self.defaults = defaults
        self.clock = clock
        self.optedOut = defaults.bool(forKey: Self.disabled)
        self.cacheKey = "AvaGram.rules.v1." + (key?.base64EncodedString() ?? "none")
        if let saved = defaults.dictionary(forKey: cacheKey + ".overrides") as? [String: Int] {
            for (name, value) in saved {
                if let field = AvaLiveRules.Key(rawValue: name), field != .refreshMinutes,
                   field.range.1.contains(value) { overrides[field] = value }
            }
        }
        if let key, let data = defaults.data(forKey: cacheKey),
           let rules = AvaLiveRules.verify(data, key: key, build: build, now: clock(), allowExpired: true) {
            self.cached = data
            self.accepted = rules
            self.effective = rules.applying(overrides)
        }
    }

    public var configured: Bool { key?.count == 32 && build > 0 }
    public var enabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return configured && !optedOut
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            optedOut = !newValue
            defaults.set(optedOut, forKey: Self.disabled)
        }
    }

    public var current: AvaLiveRules {
        lock.lock()
        defer { lock.unlock() }
        return !optedOut && accepted.expiresAt > clock() ? effective : .builtIn
    }

    public var localChoices: [AvaLiveRules.Key: Int] {
        lock.lock()
        defer { lock.unlock() }
        return overrides
    }

    /// Only a local tap can call this method. Do not silently follow a changed
    /// preset. The selected values survive future signed rules verbatim.
    @discardableResult
    public func choose(_ values: [AvaLiveRules.Key: Int], resetting: Set<AvaLiveRules.Key> = [], revision: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !optedOut, accepted.revision == revision, accepted.expiresAt > clock(),
              values.allSatisfy({ $0.key != .refreshMinutes && $0.key.range.1.contains($0.value) }) else { return false }
        for field in resetting { overrides.removeValue(forKey: field) }
        overrides.merge(values) { _, new in new }
        effective = accepted.applying(overrides)
        defaults.set(Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.rawValue, $0.value) }), forKey: cacheKey + ".overrides")
        return true
    }

    public func accept(_ data: Data) -> Acceptance {
        guard let key, let rules = AvaLiveRules.verify(data, key: key, build: build, now: clock()) else { return .rejected }
        lock.lock()
        defer { lock.unlock() }
        guard !optedOut, rules.revision >= accepted.revision else { return .rejected }
        if rules.revision == accepted.revision { return data == cached ? .unchanged : .rejected }
        accepted = rules
        effective = rules.applying(overrides)
        cached = data
        defaults.set(data, forKey: cacheKey)
        return .updated
    }
}
