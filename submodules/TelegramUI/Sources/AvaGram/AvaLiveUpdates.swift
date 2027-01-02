import Foundation
#if canImport(TelegramCore)
import TelegramCore
#endif

/// No identity, cookies, app credentials or chat data are attached to this GET.
/// The delegate runs on the main queue. A redirect can never choose a new host.
final class AvaRuleRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var bytes = Data()
    private var session: URLSession?
    private var completion: ((Data?) -> Void)?
    private let url: URL

    init(url: URL) { self.url = url }

    func start(_ completion: @escaping (Data?) -> Void) {
        self.completion = completion
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = session
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("AvaGram-Rules/1", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request).resume()
    }

    func cancel() {
        completion = nil
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, http.expectedContentLength <= Int64(AvaLiveRules.byteLimit),
              http.mimeType == "application/json" else { completionHandler(.cancel); return }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= AvaLiveRules.byteLimit - bytes.count else { dataTask.cancel(); return }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let callback = completion
        completion = nil
        session.finishTasksAndInvalidate()
        self.session = nil
        callback?(error == nil && !bytes.isEmpty ? bytes : nil)
    }
}

/// All lifecycle entry points are called on the app's main queue.
final class AvaLiveUpdates {
    static let shared = AvaLiveUpdates()
    static let changed = Notification.Name("AvaGram.liveRulesChanged")
    private let store = AvaRuleStore.shared
    private var request: AvaRuleRequest?
    private var timer: DispatchWorkItem?
    private var lastAttempt: TimeInterval?
    private var foreground = false
    private var activeHost: String?
    private(set) var lastResult: String?
    private var failed = false

    var status: String {
        if !store.configured { return "Встроенные настройки" }
        if !store.enabled { return "Автообновления выключены" }
        let rules = store.current
        let title = rules.revision == 0 ? "Встроенные настройки" : "Версия " + String(rules.revision)
        if request != nil { return title + " · Проверяем…" }
        return failed ? title + " · Проверка не удалась" : title
    }

    func activate() {
        guard store.configured else { return }
        foreground = true
        if activeHost != AvaWire.host {
            cancel()
            activeHost = AvaWire.host
            lastAttempt = nil
            lastResult = nil
            failed = false
        }
        check()
    }

    func pause() {
        foreground = false
        if request != nil { lastAttempt = nil }
        cancel()
    }

    private func cancel() {
        timer?.cancel()
        timer = nil
        request?.cancel()
        request = nil
    }

    func setEnabled(_ enabled: Bool) {
        cancel()
        store.enabled = enabled
        lastResult = nil
        lastAttempt = nil
        failed = false
        notify()
        if enabled { activate() }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    private func schedule(after delay: TimeInterval) {
        timer?.cancel()
        guard foreground, store.enabled else { return }
        let work = DispatchWorkItem { [weak self] in self?.check() }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1.0, delay), execute: work)
    }

    func check(manual: Bool = false) {
        guard store.enabled, foreground, request == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let interval = failed ? 120.0 : Double(store.current[.refreshMinutes]) * 60
        if !manual, let lastAttempt, now - lastAttempt < interval {
            schedule(after: interval - (now - lastAttempt))
            return
        }
        let host = AvaWire.host
        guard AvaWire.validHost(host), let url = URL(string: "https://" + host + "/avagram/v1.json") else { return }
        let next = AvaRuleRequest(url: url)
        request = next
        lastAttempt = now
        timer?.cancel()
        notify()
        next.start { [weak self, weak next] bytes in
            guard let self, let next, self.request === next else { return }
            self.request = nil
            guard self.store.enabled, self.foreground, AvaWire.host == host else { return }
            let result = bytes.map { self.store.accept($0) } ?? .rejected
            self.failed = result == .rejected
            switch result {
            case .updated: self.lastResult = "Настройки обновлены"
            case .unchanged: self.lastResult = "Установлена последняя версия"
            case .rejected: self.lastResult = "Не удалось получить или проверить файл. Прежние настройки сохранены."
            }
            self.notify()
            self.schedule(after: self.failed ? 120 : Double(self.store.current[.refreshMinutes]) * 60)
        }
    }
}
