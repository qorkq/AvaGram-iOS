import Foundation

/// A change of domain must be authenticated by the existing installation.
/// The TLS certificate may rotate independently of the server signing key.
enum AvaCallTransport {
    enum Failure: LocalizedError {
        case invalid, identity, missingIdentity, membership, unreachable, busy, storage

        var errorDescription: String? {
            switch self {
            case .invalid: return "Введите домен без пути, например calls.example.org."
            case .identity: return "Сервер не подтвердил свою подлинность. Проверьте домен и ключ сервера."
            case .missingIdentity: return "В этой сборке нет ключа сервера AvaCall. Установите персональную сборку."
            case .membership: return "На сервере нет привязки этого iPhone. Перенесите данные AvaCall вместе с доменом."
            case .unreachable: return "Нет ответа от AvaCall. Проверьте домен, интернет и сертификат HTTPS."
            case .busy: return "Завершите звонок или подключение устройства и повторите попытку."
            case .storage: return "Не удалось записать адрес в Связку ключей. Разблокируйте iPhone и повторите попытку."
            }
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func send(_ packet: AvaWire.Packet, on socket: URLSessionWebSocketTask) async throws {
        let data = try JSONEncoder().encode(packet)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private static func read(_ socket: URLSessionWebSocketTask) async throws -> AvaWire.Packet {
        let bytes: Data
        switch try await socket.receive() {
        case let .string(value): bytes = Data(value.utf8)
        case let .data(value): bytes = value
        @unknown default: throw Failure.identity
        }
        guard bytes.count <= 4096, let packet = try? JSONDecoder().decode(AvaWire.Packet.self, from: bytes) else {
            throw Failure.identity
        }
        return packet
    }

    /// The first message contains only a random challenge. Do not send a
    /// device token until this exact socket proves the configured identity.
    static func prove(_ socket: URLSessionWebSocketTask, host: String, key: Data? = AvaWire.serverKey) async throws {
        guard let key else { throw Failure.missingIdentity }
        let nonce = AvaWire.challenge()
        try await send(AvaWire.Packet(kind: "probe", id: nonce), on: socket)
        let proof = try await read(socket)
        guard socket.currentRequest?.url?.host == host,
              AvaWire.verifiedServer(proof, nonce: nonce, host: host, key: key) else { throw Failure.identity }
    }

    /// This short-lived socket cannot displace an existing call device.
    static func check(host: String, device: AvaWire.Device?, key: Data? = AvaWire.serverKey) async throws {
        guard AvaWire.validHost(host), let url = URL(string: "wss://" + host + "/v1/calls") else { throw Failure.invalid }
        guard let key else { throw Failure.missingIdentity }
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 4096
        let timeout = DispatchWorkItem { socket.cancel(with: .goingAway, reason: nil) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }
        do {
            try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                socket.resume()
                try await prove(socket, host: host, key: key)
                try Task.checkCancellation()
                if let device {
                    try await send(AvaWire.Packet(kind: "check", token: device.id + "." + device.token), on: socket)
                    let result = try await read(socket)
                    guard result.kind == "checked", result.peer == device.id, result.key == (try device.contact).key else {
                        throw Failure.membership
                    }
                }
            }, onCancel: { socket.cancel(with: .goingAway, reason: nil) })
        } catch let error as Failure {
            throw error
        } catch {
            try Task.checkCancellation()
            if socket.closeCode == .policyViolation { throw Failure.membership }
            throw Failure.unreachable
        }
    }
}
