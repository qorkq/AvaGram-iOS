import Foundation

/// Persistent identifiers are independent of display names. Older archives keep the
/// original Russian labels, including file names supplied by the sender.
public enum AvaMediaKind: String, CaseIterable, Sendable {
    case photo, video, voice, roundVideo, audio, animation, sticker, document

    public init(label: String) {
        switch label {
        case "Фото": self = .photo
        case "Видео": self = .video
        case "Голосовое": self = .voice
        case "Кружок": self = .roundVideo
        case "Аудио": self = .audio
        case "GIF": self = .animation
        case "Стикер": self = .sticker
        default: self = .document
        }
    }

    public static let all = Set(allCases.map(\.rawValue))
}

public enum AvaRuleScope: Equatable, Sendable {
    case account
    case source(AvaChatKind)
    case chat(Int64, AvaChatKind)
}

public enum AvaTransfer: CaseIterable, Equatable, Sendable {
    case archive, wifi, mobile
}

/// Queue identity includes the account-local message and the exact resource.
/// A tap on an already queued photo promotes that request without starting a
/// second copy. No background job may use the reserved foreground slot.
protocol AvaDownloadRequest {
    var tag: String { get }
    var opened: Bool { get }
}

struct AvaDownloadQueue<Request: AvaDownloadRequest> {
    private var pending: [Request] = []
    private(set) var running: [String: Request] = [:]

    func contains(_ tag: String) -> Bool {
        running[tag] != nil || pending.contains { $0.tag == tag }
    }

    @discardableResult
    mutating func submit(_ job: Request) -> Bool {
        if let current = running[job.tag] {
            if job.opened && !current.opened { running[job.tag] = job }
            return false
        }
        if let index = pending.firstIndex(where: { $0.tag == job.tag }) {
            guard job.opened, !pending[index].opened else { return false }
            pending.remove(at: index)
        }
        if job.opened {
            // Keep explicit requests in the order the user made them.
            let index = pending.firstIndex(where: { !$0.opened }) ?? pending.endIndex
            pending.insert(job, at: index)
        } else {
            guard pending.count < AvaLiveRules.current[.downloadQueue] else { return false }
            pending.append(job)
        }
        return true
    }

    mutating func startNext() -> Request? {
        guard let next = pending.first, running.count < (next.opened ? 3 : AvaLiveRules.current[.backgroundDownloads]) else { return nil }
        pending.removeFirst()
        running[next.tag] = next
        return next
    }

    @discardableResult
    mutating func finish(_ tag: String) -> Request? {
        running.removeValue(forKey: tag)
    }

    mutating func cancelPending(where matches: (Request) -> Bool) {
        pending.removeAll(where: matches)
    }

    mutating func removeAll() {
        pending.removeAll()
        running.removeAll()
    }
}

/// nil inherits this field from the parent rule. An empty set explicitly disables
/// every file type for that destination, even when the parent enables them all.
public struct AvaMediaRule: Codable, Equatable, Sendable {
    public var archive: Set<String>?
    public var wifi: Set<String>?
    public var mobile: Set<String>?
    public var wifiMB: Int?
    public var mobileMB: Int?
    public var saveText: Bool?
    public var keepRevisions: Bool?
    public var fetchUnopened: Bool?
    public var fetchOnOpen: Bool?
    public var ageDays: Int?
    public init() {}

    public subscript(_ destination: AvaTransfer) -> Set<String>? {
        get {
            switch destination {
            case .archive: return archive
            case .wifi: return wifi
            case .mobile: return mobile
            }
        }
        set {
            switch destination {
            case .archive: archive = newValue
            case .wifi: wifi = newValue
            case .mobile: mobile = newValue
            }
        }
    }

    func inheriting(_ parent: Self) -> Self {
        var result = self
        for field in AvaTransfer.allCases { result[field] = self[field] ?? parent[field] }
        result.wifiMB = wifiMB ?? parent.wifiMB
        result.mobileMB = mobileMB ?? parent.mobileMB
        result.saveText = saveText ?? parent.saveText
        result.keepRevisions = keepRevisions ?? parent.keepRevisions
        result.fetchUnopened = fetchUnopened ?? parent.fetchUnopened
        result.fetchOnOpen = fetchOnOpen ?? parent.fetchOnOpen
        result.ageDays = ageDays ?? parent.ageDays
        return result
    }

    public func types(_ destination: AvaTransfer) -> Set<String> {
        (self[destination] ?? AvaMediaKind.all).intersection(AvaMediaKind.all)
    }

    public func limit(_ destination: AvaTransfer) -> Int {
        let megabytes = destination == .wifi ? wifiMB : mobileMB
        return max(1, min(4096, megabytes ?? 25))
    }

    public func keeps(_ kind: AvaMediaKind) -> Bool {
        archive?.contains(kind.rawValue) ?? true
    }

    public func allowsFetch(_ kind: AvaMediaKind, on connection: AvaTransfer, bytes: Int64?) -> Bool {
        guard connection != .archive, keeps(kind), self[connection]?.contains(kind.rawValue) != false else { return false }
        // Some photo representations have no announced size. A larger, unknown
        // document is never requested speculatively on a metered connection.
        guard let bytes else { return kind == .photo }
        return bytes > 0 && bytes <= Int64(limit(connection)) * 1_048_576
    }

    public func shouldFetch(showingPage: Bool, age: TimeInterval) -> Bool {
        guard age.isFinite, age >= -300 else { return false }
        let days = max(0, min(365, ageDays ?? 1))
        guard days == 0 || age < Double(days) * 86400 else { return false }
        return showingPage ? fetchOnOpen == true : fetchUnopened == true
    }

    // Changing only text/history settings must not kill a pending download.
    func restricts(_ old: Self) -> Bool {
        for destination in AvaTransfer.allCases where !types(destination).isSuperset(of: old.types(destination)) { return true }
        if limit(.mobile) < old.limit(.mobile) || limit(.wifi) < old.limit(.wifi) { return true }
        if old.fetchUnopened == true && fetchUnopened != true || old.fetchOnOpen == true && fetchOnOpen != true { return true }
        let previous = old.ageDays ?? 1, next = ageDays ?? 1
        return next != 0 && (previous == 0 || next < previous)
    }
}

/// All fields are optional to tolerate preferences written by earlier releases.
/// Only the current account reads these flags, including during cold start.
public struct AvaPrivacy: Codable, Equatable, Sendable {
    public var ghost: Bool?
    public var online: Bool?
    public var stories: Bool?
    public var typing: Bool?
    public var protectedScreenshots: Bool?
    public var protectedFiles: Bool?
    public var protectedArchive: Bool?
    public var hiddenSecretShots: Bool?
    public var manualBurn: Bool?
    public var fetchOncePhotos: Bool?
    public var manualExports: Bool?
    public init() {}

    public var hidesPresence: Bool { ghost == true && online != false }
    public var hidesStories: Bool { ghost == true && stories != false }
    public var hidesTyping: Bool { ghost == true && typing != false }
}

extension AvaArchiveOptions {
    /// Called both when a job moves out of the queue and when the network
    /// changes. Never fetch old references dropped by an edit or a cleanup.
    func permitsDownload(_ item: AvaAttachment, in row: AvaRecord, source: AvaChatKind, length: Int64?,
                         on connection: AvaTransfer?, opened: Bool, showingPage: Bool, age: TimeInterval) -> Bool {
        guard includes(row.key.peer, kind: source), !row.wasCleared(item.resource), row.resources[item.resource] == nil,
              row.versions.contains(where: { $0.allResources.contains(where: { $0.resource == item.resource }) }) else { return false }
        let capacity = row.photoState == .held ? AvaVault.maxFileSize : min(AvaVault.maxFileSize, Int64(megabytes) * 1_048_576)
        guard (length ?? 1) > 0, (length ?? 1) <= capacity else { return false }
        if opened { return row.viewOnce && allowViewOnce }
        guard download, let connection else { return false }
        if row.viewOnce && !(canHoldPhoto && privacy.fetchOncePhotos == true) { return false }
        let rule = resolved(.chat(row.key.peer, source))
        return rule.allowsFetch(AvaMediaKind(label: item.kind), on: connection, bytes: length)
            && (item.emojiFileId != nil ? rule.saveText != false : rule.shouldFetch(showingPage: showingPage, age: age))
    }
}

public extension AvaArchiveOptions {
    var privacy: AvaPrivacy {
        get { advancedPrivacy ?? AvaPrivacy() }
        set { advancedPrivacy = newValue }
    }
    var hideSecretShotNotice: Bool { allowSecretScreenshots && privacy.hiddenSecretShots == true }
    var canHoldPhoto: Bool { enabled && allowViewOnce && privacy.manualBurn != false }
    var exceptionPeers: Set<Int64> {
        Set(chats.keys).union((chatRules ?? [:]).keys)
    }

    func override(for scope: AvaRuleScope) -> AvaMediaRule {
        switch scope {
        case .account: return mediaRule ?? AvaMediaRule()
        case let .source(kind): return sourceRules?[kind.rawValue] ?? AvaMediaRule()
        case let .chat(id, _): return chatRules?[id] ?? AvaMediaRule()
        }
    }

    mutating func setRule(_ rule: AvaMediaRule, for scope: AvaRuleScope) {
        let saved = rule == AvaMediaRule() ? nil : rule
        switch scope {
        case .account: mediaRule = saved
        case let .source(kind):
            var values = sourceRules ?? [:]
            values[kind.rawValue] = saved
            sourceRules = values.isEmpty ? nil : values
        case let .chat(id, kind):
            var values = chatRules ?? [:]
            values[id] = saved
            chatRules = values.isEmpty ? nil : values
            rememberKind(kind, peer: id)
        }
    }

    mutating func setChat(_ peer: Int64, kind: AvaChatKind, enabled: Bool?) {
        chats[peer] = enabled
        rememberKind(kind, peer: peer)
    }

    private mutating func rememberKind(_ kind: AvaChatKind, peer: Int64) {
        var kinds = exceptionKinds ?? [:]
        if chats[peer] == nil && chatRules?[peer] == nil {
            kinds[peer] = nil
        } else if kind != .unavailable { kinds[peer] = kind }
        exceptionKinds = kinds.isEmpty ? nil : kinds
    }

    mutating func resetChat(_ peer: Int64) {
        setChat(peer, kind: .unavailable, enabled: nil)
        setRule(AvaMediaRule(), for: .chat(peer, .unavailable))
    }

    func resolved(_ scope: AvaRuleScope) -> AvaMediaRule {
        var result = override(for: .account)
        switch scope {
        case .account: return result
        case let .source(kind), let .chat(_, kind):
            let feed = kind == .group || kind == .channel
            if result.fetchUnopened == nil { result.fetchUnopened = !feed || downloadBackgroundFeeds }
            if result.fetchOnOpen == nil { result.fetchOnOpen = feed }
            result = override(for: .source(kind)).inheriting(result)
            if case .chat = scope { result = override(for: scope).inheriting(result) }
            return result
        }
    }
}
