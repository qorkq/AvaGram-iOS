import AVFoundation
import CallKit
import CryptoKit
import Foundation
import UIKit
#if canImport(TelegramCore)
import TelegramCore
#endif

/// AvaCall contacts are pinned locally. The signaling service never receives Telegram account or peer IDs.
final class AvaCallClient: NSObject, CXProviderDelegate {
    static let shared = AvaCallClient()
    static let changed = Notification.Name("AvaGram.callChanged")
    static let contactsChanged = Notification.Name("AvaGram.callContactsChanged")
    static func binding(account: Int64, peer: Int64) -> String { "\(account)/\(peer)" }
    private static let deviceName = "avacall.device.v1"
    private static let pendingName = "avacall.pending.v1"
    private let session: URLSession
    private var provider: CXProvider?
    private let controller = CXCallController()
    private var socket: URLSessionWebSocketTask?
    // Contact menus can query the value on a data queue. Mutations stay on the main queue.
    private let deviceLock = NSLock()
    private var storedDevice: AvaWire.Device?
    private var device: AvaWire.Device? {
        get {
            deviceLock.lock()
            defer { deviceLock.unlock() }
            return storedDevice
        }
        set {
            deviceLock.lock()
            let changed = storedDevice?.contacts != newValue?.contacts
            storedDevice = newValue
            deviceLock.unlock()
            if changed { NotificationCenter.default.post(name: Self.contactsChanged, object: self) }
        }
    }
    private var pushToken: String?
    private var reconnect: DispatchWorkItem?
    private var retries = 0
    private var started = false
    private var isEnrolling = false
    private var isCheckingServer = false
    private var verifiedConnection = false
    private var foreground = true
    private var systemAudio = false
    private(set) var online = false
    private(set) var pushAvailable = false
    private(set) var alertsAvailable = false
    private(set) var alertsEnabled = false
    private var alertRequest: (id: UUID, kind: String, completion: (Bool) -> Void)?
    private(set) var status = "Нет соединения"
    private(set) var live: Call?
    private weak var screen: AvaCallScreen?
    var localContact: AvaWire.Contact? { try? device?.contact }

    final class Call {
        let uuid: UUID
        let peer: AvaWire.Contact
        let video: Bool
        let caller: Bool
        let code: String
        let media = AvaCallMedia()
        let ringback = AvaRingback()
        var ending = false
        var interrupted = false
        var id: String { uuid.uuidString.lowercased() }
        var phase: String
        var connectedAt: Date?
        var usingSystem = false
        var requested = false
        var accepted = false
        var sentAccept = false
        var receivedDescription = false
        var requestedMicrophone = false
        var muted = false
        var speaker = false
        var cameraEnabled: Bool
        var systemAnswer: CXAnswerCallAction?
        var incomingReady = false
        var waitingForAnswerAction = false
        var presentationPending = false
        init(uuid: UUID, peer: AvaWire.Contact, video: Bool, caller: Bool, code: String) {
            self.uuid = uuid
            self.peer = peer
            self.video = video
            self.caller = caller
            self.code = code
            self.cameraEnabled = video
            self.phase = caller ? "Вызов…" : (video ? "Входящий видеозвонок" : "Входящий аудиозвонок")
        }
    }

    private override init() {
        self.session = AvaCallTransport.session
        super.init()
    }

    func start() {
        guard !started else { return }
        started = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(wake), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(audioInterruption(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(wake), name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        restore()
        if UIApplication.shared.applicationState == .active { AvaLiveUpdates.shared.activate() }
        connect()
    }

    private func restore() {
        guard device == nil else { return }
        do {
            if let data = try AvaDeviceSecrets.read(Self.deviceName) {
                let restored = try JSONDecoder().decode(AvaWire.Device.self, from: data)
                _ = try restored.contact
                // A reinstall may clear preferences while retaining Keychain.
                if let host = restored.serverHost { AvaWire.selectHost(host) }
                device = restored
            }
        } catch { status = "Разблокируйте устройство для подключения" }
    }

    @objc private func wake() {
        foreground = true
        restore()
        AvaLiveUpdates.shared.activate()
        connect()
        resumeCall()
    }

    /// The wake-up URL is never proof of a call. Only a verified pending
    /// incoming packet or a caller-initiated session can reach the screen.
    func openPendingCall() {
        start()
        restore()
        connect()
        resumeCall()
    }

    private func resumeCall() {
        guard let call = live, !call.ending else { return }
        present(call)
        if call.caller { startOutgoingWhenReady(call) }
    }

    @objc private func background() {
        foreground = false
        AvaLiveUpdates.shared.pause()
        if live == nil { disconnect() }
    }

    func contact(for binding: String) -> AvaWire.Contact? { device?.contacts[binding] }
    private func save(_ value: AvaWire.Device) throws {
        var value = value
        value.serverHost = AvaWire.host
        try AvaDeviceSecrets.write(JSONEncoder().encode(value), name: Self.deviceName, afterUnlock: true)
        device = value
        refresh()
    }

    func pair(_ contact: AvaWire.Contact?, binding: String) throws {
        guard var value = device, contact?.id != value.id, live == nil else { throw ConnectionError.invalid }
        if let contact, value.contacts.values.contains(where: { $0.id == contact.id && $0.key != contact.key }) {
            throw ConnectionError.keyChanged
        }
        value.contacts[binding] = contact
        try save(value)
    }

    enum ConnectionError: LocalizedError {
        case invalid, keyChanged, expired, network, busy
        var errorDescription: String? {
            switch self {
            case .invalid: return "Проверьте ссылку и убедитесь, что она принадлежит собеседнику."
            case .keyChanged: return "Ключ этого контакта изменился. Удалите старую привязку и сверьте новую ссылку с собеседником."
            case .expired: return "Приглашение уже использовано или истекло."
            case .network: return "Нет ответа от сервера звонков. Проверьте подключение и повторите попытку."
            case .busy: return "Сейчас уже идёт звонок или подключение устройства."
            }
        }
    }

    @MainActor
    func changeServer(to host: String) async throws {
        guard AvaWire.validHost(host) else { throw AvaCallTransport.Failure.invalid }
        guard !isEnrolling, !isCheckingServer, live == nil, alertRequest == nil else { throw AvaCallTransport.Failure.busy }
        let previous = AvaWire.host
        let expected = device
        isCheckingServer = true
        defer { isCheckingServer = false }
        try await AvaCallTransport.check(host: host, device: expected)
        try Task.checkCancellation()
        // Incoming calls and edits to contacts can arrive while awaiting the probe.
        guard foreground, live == nil, alertRequest == nil, device?.token == expected?.token, AvaWire.host == previous else {
            throw AvaCallTransport.Failure.busy
        }
        guard host != previous else { connect(); return }
        if var value = device {
            value.serverHost = host
            do {
                try AvaDeviceSecrets.write(JSONEncoder().encode(value), name: Self.deviceName, afterUnlock: true)
            } catch { throw AvaCallTransport.Failure.storage }
            device = value
        }
        AvaWire.selectHost(host)
        AvaLiveUpdates.shared.activate()
        pushAvailable = false
        alertsEnabled = false
        retries = 0
        disconnect()
        connect()
    }

    func enroll(_ raw: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard !isEnrolling, !isCheckingServer, device == nil, live == nil else { completion(.failure(ConnectionError.busy)); return }
        guard let (id, invitation) = AvaWire.parse(raw, purpose: "invite") else { completion(.failure(ConnectionError.invalid)); return }
        do {
            let pending = try AvaDeviceSecrets.read(Self.pendingName).flatMap { try? JSONDecoder().decode(AvaWire.Device.self, from: $0) }
            let candidate: AvaWire.Device
            if let pending, pending.id == id { candidate = pending }
            else {
                candidate = AvaWire.Device(id: id)
                try AvaDeviceSecrets.write(JSONEncoder().encode(candidate), name: Self.pendingName, afterUnlock: true)
            }
            let host = AvaWire.host
            var request = URLRequest(url: AvaWire.enroll)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["invite": id + "." + invitation, "token": candidate.token, "key": candidate.contact.key])
            isEnrolling = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isEnrolling = false }
                do {
                    try await AvaCallTransport.check(host: host, device: nil)
                    guard self.device == nil, AvaWire.host == host else { throw ConnectionError.busy }
                    let (data, response) = try await self.session.data(for: request)
                    guard let http = response as? HTTPURLResponse, http.url == AvaWire.enroll, AvaWire.host == host else {
                        throw ConnectionError.network
                    }
                    if http.statusCode == 403 { throw ConnectionError.expired }
                    guard http.statusCode == 200, let reply = try? JSONDecoder().decode([String: String].self, from: data),
                          reply["id"] == id, self.device == nil else { throw ConnectionError.network }
                    try self.save(candidate)
                    try? AvaDeviceSecrets.delete(Self.pendingName)
                    self.connect()
                    completion(.success(()))
                } catch is URLError {
                    completion(.failure(ConnectionError.network))
                } catch { completion(.failure(error)) }
            }
        } catch { completion(.failure(error)) }
    }

    private func ensureProvider() -> CXProvider {
        if let provider { return provider }
        let config = CXProviderConfiguration()
        config.supportsVideo = true
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        config.includesCallsInRecents = false
        let value = CXProvider(configuration: config)
        value.setDelegate(self, queue: .main)
        provider = value
        return value
    }

    @objc private func audioInterruption(_ notification: Notification) {
        guard let call = live, let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let options = AVAudioSession.InterruptionOptions(rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
        call.interrupted = type == .began || !options.contains(.shouldResume)
        updateRingback()
    }

    private func updateRingback() {
        guard let call = live else { return }
        call.ringback.update(playing: AvaRingback.shouldPlay(
            outgoing: call.caller, dialed: call.requested,
            audioActive: (!call.usingSystem || systemAudio) && !call.interrupted,
            connected: call.connectedAt != nil, ending: call.ending
        ))
    }

    private func refresh() {
        updateRingback()
        NotificationCenter.default.post(name: Self.changed, object: self)
        screen?.update()
    }

    func connect() {
        guard let device, socket == nil, foreground || live != nil else { return }
        reconnect?.cancel()
        status = "Подключение…"
        let host = AvaWire.host
        let task = session.webSocketTask(with: AvaWire.signaling)
        task.maximumMessageSize = 96 * 1024
        socket = task
        task.resume()
        Task { @MainActor [weak self, weak task] in
            guard let task, let self, self.socket === task else { return }
            do {
                try await AvaCallTransport.prove(task, host: host)
                guard self.socket === task, AvaWire.host == host, self.device?.token == device.token else { return }
                self.verifiedConnection = true
                self.send(AvaWire.Packet(kind: "auth", token: device.id + "." + device.token))
                self.listen(task)
            } catch {
                guard self.socket === task else { return }
                self.lost(task)
                if let failure = error as? AvaCallTransport.Failure {
                    self.status = failure.errorDescription ?? "Проверьте сервер"
                    self.refresh()
                }
            }
        }
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self, weak task] in
            if let self, let task, self.socket === task, !self.online { self.lost(task) }
        }
    }

    private func disconnect() {
        reconnect?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        verifiedConnection = false
        online = false
        alertsAvailable = false
        finishAlertRequest(false)
        status = "Нет соединения"
        refresh()
    }

    private func lost(_ task: URLSessionWebSocketTask) {
        guard task === socket else { return }
        let revoked = verifiedConnection && task.closeCode == .policyViolation
        disconnect()
        if live != nil { finish("Соединение прервано", tellPeer: false, reason: .failed) }
        if revoked {
            status = "Устройство отозвано. Введите новое приглашение."
            try? AvaDeviceSecrets.delete(Self.deviceName)
            device = nil
            refresh()
            return
        }
        guard foreground, device != nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        retries += 1
        reconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(Double(AvaLiveRules.current[.reconnectCapSeconds]), pow(2.0, Double(min(6, retries)))), execute: work)
    }

    private func listen(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self, weak task] result in
            DispatchQueue.main.async {
                guard let self, let task, self.socket === task else { return }
                guard case let .success(message) = result else { self.lost(task); return }
                let bytes: Data
                switch message {
                case let .string(value): bytes = Data(value.utf8)
                case let .data(value): bytes = value
                @unknown default: self.lost(task); return
                }
                guard let packet = try? JSONDecoder().decode(AvaWire.Packet.self, from: bytes) else { self.lost(task); return }
                self.handle(packet)
                if self.socket === task { self.listen(task) }
            }
        }
    }

    private func send(_ packet: AvaWire.Packet) {
        guard verifiedConnection, let task = socket, let data = try? JSONEncoder().encode(packet), let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self, weak task] error in
            if error != nil { DispatchQueue.main.async { if let task { self?.lost(task) } } }
        }
    }

    func updateToken(_ data: Data?) {
        pushToken = data?.map { String(format: "%02x", $0) }.joined() ?? ""
        registerPush()
    }

    func changeAlerts(disable: Bool, completion: @escaping (Bool) -> Void) {
        guard online, alertsAvailable, foreground, alertRequest == nil else { completion(false); return }
        let kind = disable ? "disableAlerts" : "alertCode"
        let id = UUID()
        alertRequest = (id, kind, completion)
        send(AvaWire.Packet(kind: kind))
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.alertRequest?.id == id else { return }
            self.finishAlertRequest(false)
        }
    }

    private func finishAlertRequest(_ ok: Bool) {
        let request = alertRequest
        alertRequest = nil
        request?.completion(ok)
    }

    private func registerPush() {
        if online, pushAvailable, let token = pushToken { send(AvaWire.Packet(kind: "push", token: token)) }
    }

    private func trustedCall(_ p: AvaWire.Packet) -> Call? {
        guard let device, let id = p.id, let uuid = UUID(uuidString: id),
              let peer = device.contacts.values.first(where: { $0.id == p.peer && $0.key == p.key }),
              device.check(p, kind: "dial", peer: peer), let code = try? device.verification(call: id, peer: peer) else { return nil }
        return Call(uuid: uuid, peer: peer, video: p.video ?? false, caller: false, code: code)
    }

    func receivePush(_ value: Any, completion: @escaping () -> Void) {
        restore()
        let packet = (try? JSONSerialization.data(withJSONObject: value)).flatMap { try? JSONDecoder().decode(AvaWire.Packet.self, from: $0) }
        if let packet, let call = trustedCall(packet), live == nil {
            live = call
            reportIncoming(call, completion: completion)
            connect()
        } else if let id = packet?.id, live?.id == id {
            completion()
        } else {
            // Every VoIP push must go through CallKit, including one whose key was just removed.
            let uuid = UUID()
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: "AvaCall")
            let provider = ensureProvider()
            provider.reportNewIncomingCall(with: uuid, update: update) { _ in
                provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
                completion()
            }
        }
    }

    private func reportIncoming(_ call: Call, completion: @escaping () -> Void) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: call.peer.id)
        update.localizedCallerName = "AvaCall · " + call.peer.id
        update.hasVideo = call.video
        update.supportsDTMF = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsHolding = false
        call.usingSystem = true
        ensureProvider().reportNewIncomingCall(with: call.uuid, update: update) { [weak self] error in
            DispatchQueue.main.async {
                defer { completion() }
                guard let self, self.live === call else { return }
                if let error {
                    call.usingSystem = false
                    let code = (error as NSError).code
                    guard self.foreground, code != CXErrorCodeIncomingCallError.filteredByDoNotDisturb.rawValue,
                          code != CXErrorCodeIncomingCallError.filteredByBlockList.rawValue else {
                        self.finish("Вызов недоступен", tellPeer: true, reason: .failed)
                        return
                    }
                }
                // Wait for CallKit's filtering decision. A foreground recipient
                // can now answer directly, even with a banner-style system UI.
                call.incomingReady = true
                self.present(call)
                self.refresh()
            }
        }
        scheduleTimeout(call)
    }

    private func handle(_ p: AvaWire.Packet) {
        guard let device else { return }
        if p.kind == "ready" {
            guard p.peer == device.id else { disconnect(); return }
            online = true
            pushAvailable = p.pushAvailable ?? false
            alertsAvailable = p.alertsAvailable ?? false
            alertsEnabled = p.alertsEnabled ?? false
            retries = 0
            status = "В сети"
            registerPush()
            resumeCall()
            refresh()
            return
        }
        if p.kind == "alerts" {
            alertsEnabled = p.alertsEnabled ?? false
            if !alertsEnabled, alertRequest?.kind == "disableAlerts" { finishAlertRequest(true) }
            refresh()
            return
        }
        if p.kind == "error", p.reason == "alertsUnavailable" {
            finishAlertRequest(false)
            return
        }
        if p.kind == "alertCode" {
            guard alertRequest?.kind == "alertCode", foreground, let token = p.token,
                  token.hasPrefix("ring-\(device.id)."), let secret = token.split(separator: ".").last,
                  token.split(separator: ".", omittingEmptySubsequences: false).count == 2,
                  Data(avaEncoded: String(secret))?.count == 32 else { finishAlertRequest(false); return }
            UIPasteboard.general.setItems([["public.utf8-plain-text": token]],
                                           options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(15 * 60)])
            finishAlertRequest(true)
            return
        }
        if p.kind == "incoming" {
            guard let call = trustedCall(p) else { send(AvaWire.Packet(kind: "end", id: p.id)); return }
            if let current = live {
                if current.id == call.id, !current.caller, current.peer == call.peer, current.video == call.video {
                    if current.requested { acceptOnWire(current) }
                } else { send(AvaWire.Packet(kind: "end", id: p.id)) }
                return
            }
            live = call
            reportIncoming(call, completion: {})
            refresh()
            return
        }
        guard let call = live, p.id == call.id else { return }
        switch p.kind {
        case "outgoing":
            call.phase = "Ждём ответа…"
        case "accepted":
            guard !call.accepted, call.caller || call.sentAccept, p.peer == call.peer.id, (p.video ?? false) == call.video,
                  let grant = p.turn, grant.valid else { finish("Недопустимый ответ сервера", tellPeer: true, reason: .failed); return }
            call.accepted = true
            call.phase = "Устанавливаем соединение…"
            beginMedia(call, grant: grant)
        case "offer", "answer":
            guard call.accepted, !call.receivedDescription, p.kind == (call.caller ? "answer" : "offer"),
                  (p.video ?? false) == call.video, device.check(p, kind: p.kind, peer: call.peer), let sdp = p.sdp else {
                finish("Не удалось подтвердить ключ собеседника", tellPeer: true, reason: .failed); return
            }
            call.receivedDescription = true
            call.media.receive(kind: p.kind, sdp: sdp)
        case "error", "ended":
            let descriptions = [
                "offline": "Собеседник не в сети", "declined": "Вызов отклонён", "busy": "Собеседник занят",
                "cancelled": "Вызов отменён", "disconnected": "Соединение прервано", "hangup": "Звонок завершён",
                "invalidSignature": "Ошибка проверки ключей", "timeout": "Нет ответа", "unreachable": "Вызов не доставлен",
                "rateLimited": "Подождите немного перед следующим вызовом", "unknownContact": "Проверьте ссылку собеседника",
                "gone": "Вызов завершён", "deviceChanged": "Устройство подключено в другом окне"
            ]
            finish(descriptions[p.reason ?? ""] ?? "Вызов прерван", tellPeer: false, reason: p.reason == "timeout" ? .unanswered : .remoteEnded)
            return
        default: return
        }
        refresh()
    }

    @discardableResult
    func callIfPaired(binding: String, video: Bool) -> Bool {
        guard let device, let peer = device.contacts[binding] else { return false }
        if let live { present(live); return true }
        let uuid = UUID()
        guard let code = try? device.verification(call: uuid.uuidString.lowercased(), peer: peer) else {
            AvaCallScreen.notice("Проверьте ссылку контакта AvaCall.")
            return true
        }
        let next = Call(uuid: uuid, peer: peer, video: video, caller: true, code: code)
        next.phase = online ? "Вызов…" : "Соединяемся с AvaCall…"
        live = next
        present(next)
        if !online {
            connect()
            DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self, weak next] in
                guard let self, let next, self.live === next, !next.requestedMicrophone else { return }
                self.finish("Нет связи с AvaCall", tellPeer: false, reason: .failed)
            }
        }
        startOutgoingWhenReady(next)
        return true
    }

    private func startOutgoingWhenReady(_ next: Call) {
        guard live === next, next.caller, online, foreground, !next.ending, !next.requestedMicrophone else { return }
        next.phase = "Вызов…"
        requestPermissions(next) { [weak self] in
            guard let self, self.live === next, !next.ending else { return }
            guard self.online else { self.finish("Нет связи с AvaCall", tellPeer: false, reason: .failed); return }
            let start = CXStartCallAction(call: next.uuid, handle: CXHandle(type: .generic, value: next.peer.id))
            start.isVideo = next.video
            _ = self.ensureProvider()
            next.usingSystem = true
            self.controller.request(CXTransaction(action: start)) { [weak self] error in
                guard error != nil else { return }
                DispatchQueue.main.async {
                    guard let self, self.live === next, !next.requested else { return }
                    next.usingSystem = false
                    if self.controller.callObserver.calls.contains(where: { !$0.hasEnded }) {
                        self.finish("Сначала завершите другой звонок.", tellPeer: false, reason: .failed)
                    } else { self.dial(next) }
                }
            }
        }
    }

    private func requestPermissions(_ call: Call, completion: @escaping () -> Void) {
        call.requestedMicrophone = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.live === call else { return }
                guard granted else { self.finish("Разрешите доступ к микрофону в настройках iPhone.", tellPeer: true, reason: .failed); return }
                if call.video {
                    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                        DispatchQueue.main.async {
                            guard let self, self.live === call else { return }
                            if granted { completion() }
                            else { self.finish("Разрешите доступ к камере в настройках iPhone.", tellPeer: true, reason: .failed) }
                        }
                    }
                } else { completion() }
            }
        }
    }

    private func configureAudio(_ call: Call) throws {
        if !systemAudio { try AvaCallMedia.prepareAudio() }
        if !call.usingSystem {
            let session = AVAudioSession.sharedInstance()
            try session.setActive(true)
            AvaCallMedia.activate(session)
        }
    }

    private func dial(_ call: Call) {
        guard live === call, !call.ending, !call.requested, let device, online else { return }
        do {
            try configureAudio(call)
            let message = try device.packet(kind: "dial", call: call.id, peer: call.peer, video: call.video)
            call.requested = true
            call.phase = "Вызов…"
            if call.usingSystem { provider?.reportOutgoingCall(with: call.uuid, startedConnectingAt: Date()) }
            send(message)
            scheduleTimeout(call)
            refresh()
        } catch { finish("Не удалось начать звонок", tellPeer: true, reason: .failed) }
    }

    private func scheduleTimeout(_ call: Call) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(AvaLiveRules.current[.callAlertSeconds])) { [weak self, weak call] in
            if let self, let call, self.live === call, !call.accepted {
                self.finish("Нет ответа", tellPeer: true, reason: .unanswered)
            }
        }
    }

    /// The app's green button and the system Answer button converge on the
    /// same CXAnswerCallAction. Neither an incoming link nor a screen can answer.
    func answer() {
        guard let call = live, !call.caller, call.incomingReady, !call.ending,
              !call.waitingForAnswerAction, !call.requestedMicrophone else { return }
        guard call.usingSystem else { answerGranted(call); return }
        call.waitingForAnswerAction = true
        refresh()
        let action = CXAnswerCallAction(call: call.uuid)
        controller.request(CXTransaction(action: action)) { [weak self, weak call] error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                guard let self, let call, self.live === call, !call.requestedMicrophone, !call.ending else { return }
                call.waitingForAnswerAction = false
                call.phase = "Ответьте через системную панель или повторите попытку"
                self.refresh()
            }
        }
    }

    private func answerGranted(_ call: Call) {
        guard live === call, !call.caller, !call.ending, !call.requestedMicrophone else { return }
        call.waitingForAnswerAction = false
        call.phase = "Подключение…"
        requestPermissions(call) { [weak self] in
            guard let self, self.live === call, !call.ending else { return }
            do { try self.configureAudio(call) } catch {
                self.finish("Не удалось включить микрофон", tellPeer: true, reason: .failed)
                return
            }
            call.requested = true
            call.phase = "Подключение…"
            self.present(call)
            self.acceptOnWire(call)
            self.refresh()
        }
        refresh()
    }

    private func acceptOnWire(_ call: Call) {
        guard live === call, !call.ending, !call.sentAccept, call.requested else { return }
        guard online else { connect(); return }
        call.sentAccept = true
        send(AvaWire.Packet(kind: "accept", id: call.id))
        call.systemAnswer?.fulfill()
        call.systemAnswer = nil
    }

    private func beginMedia(_ call: Call, grant: AvaWire.Relay) {
        let media = call.media
        media.descriptionReady = { [weak self, weak call] kind, sdp in
            guard let self, let call, self.live === call, let device = self.device else { return }
            do { self.send(try device.packet(kind: kind, call: call.id, peer: call.peer, video: call.video, sdp: sdp)) }
            catch { self.finish("Не удалось подписать вызов", tellPeer: true, reason: .failed) }
        }
        media.failed = { [weak self, weak call] detail in
            guard let self, let call, self.live === call else { return }
            self.finish(detail, tellPeer: true, reason: .failed)
        }
        media.videoChanged = { [weak self] in self?.screen?.update() }
        media.connected = { [weak self, weak call] in
            guard let self, let call, self.live === call, !call.ending, call.connectedAt == nil else { return }
            call.connectedAt = Date()
            self.updateRingback()
            call.media.setMuted(call.muted)
            call.phase = "Соединение установлено"
            if call.caller, call.usingSystem { self.provider?.reportOutgoingCall(with: call.uuid, connectedAt: call.connectedAt) }
            if call.video, !AVAudioSession.sharedInstance().currentRoute.outputs.contains(where: {
                $0.portType != .builtInReceiver && $0.portType != .builtInSpeaker
            }) { self.setSpeaker(true) }
            self.refresh()
        }
        media.begin(turn: grant, video: call.video, caller: call.caller)
        // Keep the microphone closed until the local progress tone has stopped.
        media.setMuted(call.connectedAt == nil || call.muted)
        if call.video, !call.cameraEnabled { media.setCamera(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self, weak call] in
            if let self, let call, self.live === call, call.connectedAt == nil {
                self.finish("Не удалось соединиться через сервер", tellPeer: true, reason: .failed)
            }
        }
    }

    func toggleMute() {
        guard let call = live else { return }
        let muted = !call.muted
        if call.usingSystem {
            controller.request(CXTransaction(action: CXSetMutedCallAction(call: call.uuid, muted: muted))) { [weak self] error in
                if error != nil {
                    DispatchQueue.main.async { if self?.live === call { self?.applyMute(muted) } }
                }
            }
        } else { applyMute(muted) }
    }

    private func applyMute(_ value: Bool) {
        guard let call = live else { return }
        call.muted = value
        call.media.setMuted(call.connectedAt == nil || value)
        refresh()
    }

    func setSpeaker(_ value: Bool) {
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(value ? .speaker : .none)
            live?.speaker = value
            refresh()
        } catch { AvaCallScreen.notice("Не удалось переключить аудиовыход.") }
    }

    func toggleCamera() {
        guard let call = live, call.video else { return }
        call.cameraEnabled.toggle()
        call.media.setCamera(call.cameraEnabled)
        refresh()
    }

    func hangUp() {
        guard let call = live, !call.ending else { return }
        call.ending = true
        refresh()
        if call.usingSystem {
            controller.request(CXTransaction(action: CXEndCallAction(call: call.uuid))) { [weak self] error in
                guard error != nil else { return }
                DispatchQueue.main.async {
                    if self?.live === call { self?.finish("Звонок завершён", tellPeer: true, reason: .remoteEnded) }
                }
            }
        } else { finish("Звонок завершён", tellPeer: true, reason: .remoteEnded) }
    }

    private func finish(_ message: String, tellPeer: Bool, reason: CXCallEndedReason, bySystem: Bool = false) {
        guard let call = live else { return }
        live = nil
        call.ringback.update(playing: false)
        if tellPeer, online, !call.caller || call.requested { send(AvaWire.Packet(kind: "end", id: call.id)) }
        call.systemAnswer?.fail()
        call.systemAnswer = nil
        call.media.close()
        if call.usingSystem {
            if !bySystem { provider?.reportCall(with: call.uuid, endedAt: Date(), reason: reason) }
        } else if call.requested {
            let audio = AVAudioSession.sharedInstance()
            AvaCallMedia.deactivate(audio)
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
        if let screen { screen.ended(message) }
        else if foreground && call.caller { AvaCallScreen.notice(message) }
        screen = nil
        if !foreground { disconnect() }
        refresh()
    }

    private func present(_ call: Call, retries: Int = 40) {
        guard foreground, live === call, !call.ending, !call.presentationPending, screen == nil,
              call.caller || call.incomingReady || call.requested else { return }
        // The app may still be starting or dismissing a previous sheet. Wait
        // for its real presenter instead of stacking a call over a permission alert.
        guard UIApplication.shared.applicationState == .active, let owner = AvaCallScreen.top(),
              owner.viewIfLoaded?.window != nil, !owner.isBeingPresented, !owner.isBeingDismissed,
              owner.presentedViewController == nil, !(owner is UIAlertController), !(owner is AvaCallScreen) else {
            guard retries > 0 else { return }
            call.presentationPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak call] in
                guard let self, let call else { return }
                call.presentationPending = false
                self.present(call, retries: retries - 1)
            }
            return
        }
        let view = AvaCallScreen(client: self, call: call)
        view.modalPresentationStyle = .fullScreen
        screen = view
        owner.present(view, animated: true)
    }

    func providerDidReset(_ provider: CXProvider) {
        if live?.usingSystem == true { finish("Звонок прерван", tellPeer: true, reason: .failed, bySystem: true) }
        if systemAudio { AvaCallMedia.deactivate(AVAudioSession.sharedInstance()); systemAudio = false }
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let call = live, call.uuid == action.callUUID, call.caller, online else {
            action.fail()
            if live?.uuid == action.callUUID { finish("Нет связи с сервером", tellPeer: false, reason: .failed) }
            return
        }
        dial(call)
        if live === call && call.requested { action.fulfill() } else { action.fail() }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let call = live, call.uuid == action.callUUID, !call.caller, !call.ending,
              !call.requestedMicrophone, call.systemAnswer == nil else { action.fail(); return }
        call.systemAnswer = action
        answerGranted(call)
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard live?.uuid == action.callUUID else { action.fail(); return }
        finish("Звонок завершён", tellPeer: true, reason: .remoteEnded, bySystem: true)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard live?.uuid == action.callUUID else { action.fail(); return }
        applyMute(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        if let action = action as? CXCallAction, live?.uuid == action.callUUID {
            finish("Время ожидания истекло", tellPeer: true, reason: .failed)
        }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        systemAudio = true
        live?.interrupted = false
        AvaCallMedia.activate(audioSession)
        updateRingback()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        systemAudio = false
        updateRingback()
        AvaCallMedia.deactivate(audioSession)
    }
}
