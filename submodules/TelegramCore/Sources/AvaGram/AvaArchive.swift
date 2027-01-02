import CryptoKit
import Foundation
import Postbox
import SwiftSignalKit

/// Implemented only by the main application's account context. Extensions,
/// temporary accounts and tests without a vault keep the standard viewer.
public protocol AvaArchiveProviding: AnyObject {
    var avaArchive: AvaArchive? { get }
}

/// Shared by the account's presence manager, story receipts and its archive.
/// Load before the first foreground event, even when no settings UI exists yet.
final class AvaAccountPreferences {
    private let key: String
    private let value: Atomic<AvaArchiveOptions>
    let privacy: ValuePromise<AvaPrivacy>

    init(id: Int64) {
        let key = "avagram.archive.options." + String(id)
        self.key = key
        let saved = UserDefaults.standard.data(forKey: key)
        let initial = saved.flatMap { try? JSONDecoder().decode(AvaArchiveOptions.self, from: $0) } ?? AvaArchiveOptions()
        self.value = Atomic(value: initial)
        self.privacy = ValuePromise(initial.privacy, ignoreRepeated: true)
    }

    var current: AvaArchiveOptions { value.with { $0 } }

    func replace(_ next: AvaArchiveOptions) -> AvaArchiveOptions {
        let previous = value.swap(next)
        if let data = try? JSONEncoder().encode(next) { UserDefaults.standard.set(data, forKey: key) }
        privacy.set(next.privacy)
        return previous
    }
}

/// Per-account, on-device history. Postbox is read-only to this component.
public final class AvaArchive: AvaArchiveAccess {
    private let queue = DispatchQueue(label: "com.example.AvaGram.archive", qos: .utility)
    private let preferences: AvaAccountPreferences
    private let historyKeys = Atomic<Set<AvaMessageKey>>(value: [])
    private let keyName: String
    private let root: URL
    private let previewRoot: URL
    private let box: MediaBox
    private weak var account: Account?
    private let observer = MetaDisposable()
    private let committedPages = ValuePipe<(PeerId, [AvaRecord])>()
    private let networkObserver = MetaDisposable()
    private let exportQueue = DispatchQueue(label: "AvaGram.manualExport", qos: .userInitiated)
    private let exportGeneration = Atomic<UInt64>(value: 0)
    private var connection: AvaTransfer?
    private var downloads = AvaDownloadQueue<Job>()
    private let reporting = Atomic<Set<AvaMessageKey>>(value: [])
    private var storage: AvaVault?
    private var active: [String: DisposableSet] = [:]
    private var watching: [String: (token: MetaDisposable, job: Job)] = [:]
    private var watchOrder: [String] = []
    private var previewFolders: [AvaMessageKey: URL] = [:]
    private var observed: [AvaMessageKey: (UInt32, Date)] = [:]
    private var emojiRequests = AvaEmojiRequests()
    private var emojiLookup = DisposableSet()
    private var lastTrim = Date.distantPast
    private var notificationPending = false
    private var isLocked = false

    private struct Job: AvaDownloadRequest {
        let id: AvaMessageKey
        let peer: PeerId
        let reference: MediaResourceReference
        let contentType: MediaResourceUserContentType
        let item: AvaAttachment
        let length: Int64?
        let source: AvaChatKind
        let sentAt: Int32
        var opened = false
        var page = false
        var kind: AvaMediaKind { AvaMediaKind(label: item.kind) }
        var tag: String { id.raw + "/" + item.resource }
    }

    public init(account: Account) {
        let accountId = String(account.id.int64)
        self.preferences = account.avaPreferences
        self.keyName = "avagram.archive.key." + accountId
        self.root = URL(fileURLWithPath: account.basePath, isDirectory: true).appendingPathComponent("AvaArchive", isDirectory: true)
        self.previewRoot = FileManager.default.temporaryDirectory.appendingPathComponent("AvaPreview-" + accountId, isDirectory: true)
        self.box = account.postbox.mediaBox
        self.account = account
        self.networkObserver.set(account.networkType.start(next: { [weak self] network in
            let destination: AvaTransfer?
            switch network {
            case .none: destination = nil
            case .wifi: destination = .wifi
            #if os(iOS)
            case .cellular: destination = .mobile
            #endif
            }
            self?.queue.async { [weak self] in self?.networkChanged(destination) }
        }))
        self.observer.set(account.postbox.observeCommittedHistory(includes: { [weak self] peer, peerData, cache in
            self?.includes(peer, peer: peerData, cache: cache) ?? false
        }, changed: { [weak self] messages, removed in
            self?.receive(messages, deleted: removed, page: false, opened: false)
        }))
        self.queue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.previewRoot)
            if FileManager.default.fileExists(atPath: self.root.path) {
                try? self.trim(self.vault(), force: true)
            }
        }
    }

    deinit {
        observer.dispose()
        networkObserver.dispose()
        emojiLookup.dispose()
        for disposable in active.values { disposable.dispose() }
        for watched in watching.values { watched.token.dispose() }
        try? FileManager.default.removeItem(at: previewRoot)
    }

    public var options: AvaArchiveOptions { preferences.current }

    fileprivate func replyEpoch(for owner: Account) -> UInt64? {
        guard account === owner else { return nil }
        return exportGeneration.with { $0 }
    }

    public func setOptions(_ options: AvaArchiveOptions) {
        let previous = preferences.replace(options)
        if previous == options { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: .avaPreferencesChanged, object: self)
        }
        queue.async { [weak self] in
            guard let self else { return }
            if options.restrictsDownloads(comparedTo: previous) { self.cancelDownloads() }
            self.observed.removeAll()
            if let storage = self.storage { try? self.trim(storage, force: true) }
            self.notify()
        }
    }

    private func vault() throws -> AvaVault {
        guard !isLocked else { throw AvaVault.Failure.missing }
        if let storage { return storage }
        let secret: Data
        if let stored = try AvaDeviceSecrets.read(keyName) {
            secret = stored
        } else {
            // Never replace a missing key underneath an existing archive.
            let contents = try? FileManager.default.contentsOfDirectory(atPath: root.path)
            guard contents?.contains(where: { $0.hasSuffix(".row") }) != true else { throw AvaVault.Failure.invalid }
            secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try AvaDeviceSecrets.write(secret, name: keyName)
        }
        let value = try AvaVault(directory: root, secret: secret)
        storage = value
        _ = historyKeys.swap(value.historyKeys)
        return value
    }

    public func protectedDataUnavailable() {
        _ = exportGeneration.modify { $0 &+ 1 }
        queue.async { [weak self] in
            guard let self else { return }
            self.isLocked = true
            _ = self.historyKeys.swap([])
            self.previewFolders.removeAll()
            self.cancelDownloads()
            self.storage = nil
            self.observed.removeAll()
            self.notify()
            try? FileManager.default.removeItem(at: self.previewRoot)
        }
    }

    public func protectedDataAvailable() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isLocked = false
            self.notify()
        }
    }

    public static func chatKind(_ id: PeerId, peer: Peer?) -> AvaChatKind {
        switch id.namespace {
        case Namespaces.Peer.CloudUser: return .personal
        case Namespaces.Peer.CloudGroup: return .group
        case Namespaces.Peer.CloudChannel:
            guard let channel = peer as? TelegramChannel else { return .unavailable }
            if case .broadcast = channel.info { return .channel }
            return .group
        case Namespaces.Peer.SecretChat: return .secret
        default: return .unavailable
        }
    }

    /// Used only by renderers. It never changes forwarding permissions or
    /// Telegram's peer data, paid-media checks, or login-code handling.
    public static func protectChat(_ id: PeerId?, protected: Bool, archive: AvaArchive?) -> Bool {
        guard let id else { return protected }
        let current = archive?.options
        if id.isVerificationCodes { return true }
        if id.isTelegramNotifications || id.toInt64() == 333000 { return protected }
        if id.namespace == Namespaces.Peer.SecretChat && current?.allowSecretScreenshots != true { return true }
        return protected && current?.privacy.protectedScreenshots != true
    }

    public static func protectMedia(_ message: Message, protected: Bool, archive: AvaArchive?,
                                    opened: Bool = false, secret: Bool = false) -> Bool {
        let id = message.id.peerId
        if message.paidContent != nil || id.isVerificationCodes { return true }
        let locked = protected || message.isCopyProtected()
        if id.isTelegramNotifications || id.toInt64() == 333000 { return locked || secret }
        if opened && archive?.options.allowViewOnce == true && message.minAutoremoveOrClearTimeout == viewOnceTimeout {
            return false
        }
        if message.containsSecretMedia || message.minAutoremoveOrClearTimeout == viewOnceTimeout {
            if id.namespace == Namespaces.Peer.SecretChat && archive?.options.allowSecretScreenshots == true {
                return message.minAutoremoveOrClearTimeout == viewOnceTimeout
            }
            return true
        }
        if id.namespace == Namespaces.Peer.SecretChat {
            return archive?.options.allowSecretScreenshots != true
        }
        if secret { return true }
        return locked && archive?.options.privacy.protectedScreenshots != true
    }

    private func includes(_ peer: PeerId, peer data: Peer?, cache: CachedPeerData?) -> Bool {
        guard !peer.isVerificationCodes, !peer.isTelegramNotifications, !peer.isReplies,
              peer.toInt64() != 333000 else { return false }
        let current = options
        if Self.isProtected(peer: data, cache: cache) && current.privacy.protectedArchive != true { return false }
        return current.includes(peer.toInt64(), kind: Self.chatKind(peer, peer: data))
    }

    public static func isProtected(peer: Peer?, cache: CachedPeerData?) -> Bool {
        if let user = cache as? CachedUserData,
           user.flags.contains(.copyProtectionEnabled) || user.flags.contains(.myCopyProtectionEnabled) { return true }
        if let channel = peer as? TelegramChannel, channel.flags.contains(.copyProtectionEnabled) { return true }
        if let group = peer as? TelegramGroup, group.flags.contains(.copyProtectionEnabled) { return true }
        return false
    }

    public func permitsHistory(_ message: Message, cache: CachedPeerData?) -> Bool {
        let id = message.id.peerId
        return (!message.isCopyProtected() || options.privacy.protectedArchive == true)
            && includes(id, peer: message.peers[id], cache: cache)
    }

    /// A page already on the device can predate installation of the observer.
    public func observePage(_ messages: [Message], peer: PeerId, cache: CachedPeerData?) {
        guard !messages.isEmpty, let first = messages.first(where: { $0.id.peerId == peer }),
              includes(peer, peer: first.peers[peer], cache: cache) else { return }
        receive(messages.filter { $0.id.peerId == peer }, deleted: [], page: true, opened: false)
    }

    /// Capture is independent of whether the viewer consumes a one-time message.
    public func captureOpened(_ message: Message, cache: CachedPeerData?, displayedImage: MediaResourceId? = nil) {
        guard canCaptureOpened(message, cache: cache) else { return }
        // Open a reader while the gallery still owns the file. On iOS an open
        // descriptor stays valid even when Telegram unlinks the cache on consume.
        var readers: [String: MediaBoxFileReader] = [:]
        let selected = shouldHoldPhoto(message, cache: cache) ? nil : displayedImage
        for job in Self.jobs(for: message, displayedImage: selected) {
            if let path = box.completedResourceStoragePath(job.reference.resource),
               let reader = MediaBoxContent.reader(path: path) {
                readers[job.item.resource] = reader
            }
        }
        receive([message], deleted: [], page: false, opened: true, readers: readers, displayedImage: displayedImage)
    }

    public func canCaptureOpened(_ message: Message, cache: CachedPeerData?) -> Bool {
        options.allowViewOnce && eligibleForViewOnce(message, cache: cache)
    }

    public func eligibleForViewOnce(_ message: Message, cache: CachedPeerData?) -> Bool {
        return message.minAutoremoveOrClearTimeout == viewOnceTimeout &&
            message.flags.contains(.Incoming) &&
            (message.id.namespace == Namespaces.Message.Cloud || message.id.namespace == Namespaces.Message.SecretIncoming) &&
            !message.media.contains(where: { $0 is TelegramMediaExpiredContent || $0 is TelegramMediaPaidContent || $0 is TelegramMediaAction }) &&
            message.media.contains(where: { $0 is TelegramMediaImage || $0 is TelegramMediaFile }) &&
            permitsHistory(message, cache: cache)
    }

    public func shouldHoldPhoto(_ message: Message, cache: CachedPeerData?) -> Bool {
        guard options.canHoldPhoto, message.media.contains(where: { $0 is TelegramMediaImage }),
              eligibleForViewOnce(message, cache: cache) else { return false }
        // A cloud chat can have an independent, already running auto-delete
        // period. Only the timer belonging to the photo counts as a view.
        if let timer = message.autoclearAttribute, timer.timeout == viewOnceTimeout {
            return (timer.countdownBeginTime ?? 0) == 0
        }
        if let timer = message.autoremoveAttribute, timer.timeout == viewOnceTimeout {
            return (timer.countdownBeginTime ?? 0) == 0
        }
        return false
    }

    /// Saving an original is a local operation. It is also available before the
    /// gallery has ever been opened, and does not enqueue a Telegram receipt.
    public func savePhoto(_ message: Message, cache: CachedPeerData?, completion: @escaping (Bool) -> Void) {
        guard shouldHoldPhoto(message, cache: cache) else { completion(false); return }
        captureOpened(message, cache: cache)
        let key = Self.key(message.id)
        waitForPhoto(key, deadline: .now() + 90, completion: completion)
    }

    private func waitForPhoto(_ key: AvaMessageKey, deadline: DispatchTime, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard self.options.canHoldPhoto, !self.isLocked,
                  let vault = self.storage, let row = vault.record(key), row.photoState == .held else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            if row.keptPhoto {
                let ready = (try? vault.verifyHeldPhoto(key)) != nil
                DispatchQueue.main.async { completion(ready) }
            } else if DispatchTime.now() < deadline {
                self.queue.asyncAfter(deadline: .now() + 0.25) {
                    self.waitForPhoto(key, deadline: deadline, completion: completion)
                }
            } else { DispatchQueue.main.async { completion(false) } }
        }
    }

    /// The explicit command reports the view to Telegram. Never remove the
    /// local photo, even when the server immediately replaces the original.
    public func burnPhoto(_ message: Message, cache: CachedPeerData?, completion: @escaping (Bool) -> Void) {
        guard shouldHoldPhoto(message, cache: cache), let account else { completion(false); return }
        let key = Self.key(message.id)
        var inserted = false
        _ = reporting.modify { existing in
            var entries = existing
            inserted = entries.insert(key).inserted
            return entries
        }
        guard inserted else { completion(false); return }
        let finish: (Bool) -> Void = { [weak self] value in
            _ = self?.reporting.modify { $0.subtracting([key]) }
            DispatchQueue.main.async { completion(value) }
        }
        savePhoto(message, cache: cache) { [weak self] ready in
            guard let self, ready, self.shouldHoldPhoto(message, cache: cache) else { finish(false); return }
            self.queue.async {
                guard let vault = self.storage, let row = vault.record(key), row.keptPhoto,
                      row.photoState == .held, row.removedAt == nil else { finish(false); return }
                let expected = row.latest.attachments.first(where: { $0.kind == "Фото" && $0.isStored })?.resource
                let _ = _internal_consumeCurrentContent(postbox: account.postbox, messageId: message.id, matches: { current in
                    guard current.stableId == message.stableId, let expected,
                          self.shouldHoldPhoto(current, cache: cache),
                          Self.jobs(for: current, displayedImage: nil).contains(where: { $0.item.resource == expected }) else { return false }
                    // If another device has already consumed the cloud photo,
                    // do not rewrite its timer or present a second success.
                    return current.id.peerId.namespace == Namespaces.Peer.SecretChat ||
                        current.attributes.contains(where: { ($0 as? ConsumableContentMessageAttribute)?.consumed == false })
                }).startStandalone(next: { queued in
                    guard queued else { finish(false); return }
                    self.queue.async {
                        if let vault = self.storage { try? vault.photoReported(key) }
                        self.notify(immediate: true)
                        finish(true)
                    }
                })
            }
        }
    }

    private static func key(_ id: MessageId) -> AvaMessageKey {
        AvaMessageKey(peer: id.peerId.toInt64(), namespace: id.namespace, number: id.id)
    }

    private func receive(_ messages: [Message], deleted: [MessageId], page: Bool, opened: Bool,
                         readers: [String: MediaBoxFileReader] = [:], displayedImage: MediaResourceId? = nil) {
        queue.async { [weak self] in
            guard let self, self.options.enabled else { return }
            let now = Date()
            var changed = false
            do {
                let vault = try self.vault()
                for message in messages {
                    let key = Self.key(message.id)
                    if page, let (version, date) = self.observed[key], version == message.stableVersion, now.timeIntervalSince(date) < 20 { continue }
                    if self.observed.count > 3000 { self.observed.removeAll(keepingCapacity: true) }
                    if page { self.observed[key] = (message.stableVersion, now) }
                    let peerId = message.id.peerId
                    let peer = message.peers[peerId]
                    guard self.permitsHistory(message, cache: nil) else { continue }
                    if message.media.contains(where: { $0 is TelegramMediaExpiredContent }) {
                        if let saved = vault.record(key), saved.removedAt == nil { try vault.removed(key); changed = true }
                        continue
                    }
                    let current = self.options
                    let rule = current.resolved(.chat(key.peer, Self.chatKind(peerId, peer: peer)))
                    let held = message.minAutoremoveOrClearTimeout == viewOnceTimeout && self.shouldHoldPhoto(message, cache: nil)
                    let automatic = held && !opened && rule.keeps(.photo) && current.privacy.fetchOncePhotos == true
                    guard message.id.namespace == Namespaces.Message.Cloud || message.id.namespace == Namespaces.Message.SecretIncoming,
                          !message.media.contains(where: { $0 is TelegramMediaAction || $0 is TelegramMediaPaidContent }),
                          !(message.hasMediaViewTimer || message.minAutoremoveOrClearTimeout == viewOnceTimeout) ||
                            automatic || (opened && self.canCaptureOpened(message, cache: nil)) else { continue }
                    // A specific, deliberate open uses the separate one-time media
                    // setting. Passive capture always respects type exclusions.
                    let jobs = Self.jobs(for: message, displayedImage: held ? nil : displayedImage).filter { opened || rule.keeps($0.kind) }
                    let text = rule.saveText == false ? "" : Self.displayText(for: message)
                    guard !text.isEmpty || !jobs.isEmpty else { continue }
                    let editStamp = message.attributes.compactMap { ($0 as? EditedMessageAttribute)?.date }.max() ?? message.timestamp
                    var revision = AvaRevision(text: text, editedAt: editStamp, attachments: jobs.map(\.item))
                    if !message.text.isEmpty, text.hasPrefix(message.text), let formatting = message.attributes.compactMap({ $0 as? TextEntitiesMessageAttribute }).first {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        revision.entities = try? encoder.encode(formatting.entities)
                        if !opened, !automatic, let previous = vault.record(key) {
                            revision.emojiFiles = previous.reusableEmoji(Self.emojiIds(formatting.entities))
                        }
                    }
                    let record = AvaRecord(key: key, chat: Self.displayName(message.peers[message.id.peerId], fallback: "Чат"),
                                           sender: Self.displayName(message.author, fallback: message.flags.contains(.Incoming) ? "Собеседник" : "Вы"),
                                           sentAt: message.timestamp, group: message.groupingKey, viewOnce: opened || automatic, versions: [revision], capturedAt: now,
                                           incoming: message.flags.contains(.Incoming), authorId: message.author?.id.toInt64(), thread: message.threadId,
                                           originalStableId: message.stableId, originalStableVersion: message.stableVersion,
                                           chatKind: Self.chatKind(peerId, peer: peer), photoState: held ? .held : nil)
                    if try vault.capture(record, keepRevisions: rule.keepRevisions != false) {
                        changed = true
                        if vault.record(key)?.isEdited == true || record.viewOnce {
                            _ = self.historyKeys.modify { old in
                                if old.contains(key) { return old }
                                var result = old
                                result.insert(key)
                                return result
                            }
                        }
                    }
                    if let encoded = revision.entities, !opened, !automatic {
                        self.preserveEmoji(key: key, entities: encoded, peer: peerId, source: Self.chatKind(peerId, peer: peer),
                            sentAt: message.timestamp, associated: message.associatedMedia, page: page, vault: vault)
                    }
                    guard let saved = vault.record(key), saved.removedAt == nil, !saved.keptPhoto else { continue }
                    let stored = saved.resources
                    for var job in jobs where stored[job.item.resource] == nil && !saved.wasCleared(job.item.resource) {
                        job.opened = opened
                        job.page = page
                        let reader = readers[job.item.resource] ?? self.box.completedResourceStoragePath(job.reference.resource).flatMap { MediaBoxContent.reader(path: $0) }
                        if let reader, (try? self.store(job, reader: reader, vault: vault)) != nil {
                            changed = true
                            self.stopWatching(job.tag)
                        } else {
                            if self.canFetch(job) { self.enqueue(job) }
                            self.observeDownload(job)
                        }
                    }
                }
                for id in deleted {
                    let key = Self.key(id)
                    if let saved = vault.record(key), saved.removedAt == nil { try vault.removed(key); changed = true }
                }
                try self.trim(vault)
            } catch {
                // In particular, Keychain and protected files are intentionally unavailable while locked.
                self.observed.removeAll()
            }
            if changed { self.notify(immediate: !deleted.isEmpty) }
        }
    }

    public static func displayName(_ peer: Peer?, fallback: String) -> String {
        if let user = peer as? TelegramUser {
            let name = [user.firstName, user.lastName].compactMap { $0 }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? (user.username ?? fallback) : name
        }
        if let channel = peer as? TelegramChannel { return channel.title }
        if let group = peer as? TelegramGroup { return group.title }
        return fallback
    }

    /// Structured Telegram items have no standalone file. Preserve the readable content
    /// as a snapshot, without presenting dead vote, payment, location or game controls.
    private static func displayText(for message: Message) -> String {
        var lines = message.text.isEmpty ? [] : [message.text]
        for media in message.media {
            switch media {
            case let poll as TelegramMediaPoll:
                lines += ["Опрос · " + poll.text] + poll.options.map { "• " + $0.text }
            case let todo as TelegramMediaTodo:
                let done = Set(todo.completions.map(\.id))
                lines += [todo.text] + todo.items.map { (done.contains($0.id) ? "☑ " : "☐ ") + $0.text }
            case let contact as TelegramMediaContact:
                let name = [contact.firstName, contact.lastName].filter { !$0.isEmpty }.joined(separator: " ")
                lines += ["Контакт · " + name, contact.phoneNumber]
            case let map as TelegramMediaMap:
                lines += [map.venue?.title ?? "Геопозиция", String(format: "%.6f, %.6f", map.latitude, map.longitude)]
            case let dice as TelegramMediaDice:
                lines.append(dice.emoji + (dice.value.map { " · \($0)" } ?? ""))
            case let game as TelegramMediaGame:
                lines += ["Игра · " + game.title, game.description]
            case let invoice as TelegramMediaInvoice:
                lines += ["Счёт · " + invoice.title, invoice.description]
            case let story as TelegramMediaStory:
                lines.append(story.isMention ? "Упоминание в истории" : "История")
            case let giveaway as TelegramMediaGiveaway:
                lines.append(giveaway.prizeDescription ?? "Розыгрыш")
            case is TelegramMediaImage, is TelegramMediaFile:
                break
            default:
                if lines.isEmpty { lines.append("Вложение · просмотр недоступен") }
            }
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func jobs(for message: Message, displayedImage: MediaResourceId?) -> [Job] {
        let id = key(message.id)
        return message.media.compactMap { media -> Job? in
            let resource: MediaResource
            let name: String
            let kind: String
            let type: MediaResourceUserContentType
            let length: Int64?
            var duration: Int?
            var mimeType: String?
            var dimensions: PixelDimensions?
            var tinyPreview: Data?
            var waveform: Data?
            var artist: String?
            var title: String?
            var stickerEmoji: String?
        var roundLayout: AvaRoundVideoLayout?
            if let image = media as? TelegramMediaImage, let best = image.representations.first(where: { $0.resource.id == displayedImage }) ?? image.representations.max(by: {
                Int64($0.dimensions.width) * Int64($0.dimensions.height) < Int64($1.dimensions.width) * Int64($1.dimensions.height)
            }) {
                resource = best.resource
                dimensions = best.dimensions
                tinyPreview = image.immediateThumbnailData
                name = "Фото-\(id.number).jpg"
                kind = "Фото"
                mimeType = "image/jpeg"
                type = .image
                length = resource.size
            } else if let file = media as? TelegramMediaFile {
                resource = file.resource
                type = MediaResourceUserContentType(file: file)
                length = file.size ?? resource.size
                mimeType = file.mimeType
                tinyPreview = file.immediateThumbnailData
                for attribute in file.attributes {
                    switch attribute {
                    case let .Audio(_, seconds, name, performer, samples):
                        duration = max(0, seconds)
                        artist = performer
                        title = name
                        waveform = samples
                    case let .Video(seconds, size, flags, _, _, _, displayMetadata) where seconds.isFinite:
                        dimensions = size
                        duration = Int(min(604800, max(0, seconds.rounded())))
                        if flags.contains(.instantRoundVideo), let displayMetadata {
                            roundLayout = AvaRoundVideoLayout(seconds: seconds, metadata: displayMetadata)
                        }
                    case let .ImageSize(size): dimensions = size
                    case let .Sticker(emoji, _, _): stickerEmoji = emoji
                    default: break
                    }
                }
                let ext: String
                if file.isVoice { kind = "Голосовое"; ext = "ogg" }
                else if file.isInstantVideo { kind = "Кружок"; ext = "mp4" }
                else if file.isSticker { kind = "Стикер"; ext = file.isAnimatedSticker ? "tgs" : (file.isVideoSticker ? "webm" : "webp") }
                else if file.isAnimated || file.mimeType == "image/gif" { kind = "GIF"; ext = file.mimeType == "image/gif" ? "gif" : "mp4" }
                else if file.isVideo { kind = "Видео"; ext = "mp4" }
                else if file.isMusic { kind = "Аудио"; ext = file.mimeType == "audio/mpeg" ? "mp3" : "m4a" }
                else { kind = "Файл"; ext = "bin" }
                name = file.fileName ?? "\(kind)-\(id.number).\(ext)"
            } else { return nil }
            let reference = AnyMediaReference.message(message: MessageReference(message), media: media).resourceReference(resource)
            let item = AvaAttachment(resource: resource.id.stringRepresentation, name: name, kind: kind, duration: duration,
                                     mimeType: mimeType, width: dimensions?.width, height: dimensions?.height, waveform: waveform,
                                     artist: artist, title: title, stickerEmoji: stickerEmoji, tinyPreview: tinyPreview,
                                 localId: Int64.random(in: 1 ... Int64.max), roundLayout: roundLayout)
            return Job(id: id, peer: message.id.peerId, reference: reference, contentType: type, item: item, length: length,
                       source: chatKind(message.id.peerId, peer: message.peers[message.id.peerId]), sentAt: message.timestamp)
        }
    }

    private static func emojiIds(_ entities: [MessageTextEntity]) -> Set<Int64> {
        var ids = Set<Int64>()
        for entity in entities {
            if case let .CustomEmoji(_, fileId) = entity.type { ids.insert(fileId) }
        }
        return ids
    }

    /// Older builds kept ranges but no documents. Only request a repair
    /// for cells Telegram is actually laying out, never for a whole channel.
    fileprivate func restoreEmoji(_ key: AvaMessageKey, peer: PeerId, fallback: AvaChatKind) {
        queue.async { [weak self] in
            guard let self, let vault = self.storage, !self.isLocked,
                  let row = vault.record(key), !row.viewOnce, row.removedAt != nil,
                  let entities = row.latest.entities else { return }
            let source = row.chatKind ?? fallback
            guard self.options.showDeleted, self.options.includes(key.peer, kind: source),
                  self.options.resolved(.chat(key.peer, source)).saveText != false else { return }
            self.preserveEmoji(key: key, entities: entities, peer: peer, source: source,
                               sentAt: row.sentAt, associated: [:], page: true, vault: vault)
        }
    }

    /// Inline emoji belong to their text ranges. Preserve a local file once
    /// per document and message, even when it occurs more than once in a caption.
    private func preserveEmoji(key: AvaMessageKey, entities: Data, peer: PeerId, source: AvaChatKind, sentAt: Int32,
                               associated: [MediaId: Media], page: Bool, vault: AvaVault) {
        guard let formatted = try? JSONDecoder().decode([MessageTextEntity].self, from: entities),
              let row = vault.record(key), !row.viewOnce,
              let version = row.versions.last(where: { $0.entities == entities }) else { return }
        var ids = Self.emojiIds(formatted)
        for item in version.emojiFiles ?? [] where item.isStored {
            if let id = item.emojiFileId { ids.remove(id) }
        }
        guard !ids.isEmpty else { return }
        var known: [TelegramMediaFile] = []
        var missing: [Int64] = []
        for id in ids.sorted() {
            if let file = associated[MediaId(namespace: Namespaces.Media.CloudFile, id: id)] as? TelegramMediaFile {
                known.append(file)
            } else { missing.append(id) }
        }
        if !known.isEmpty {
            saveEmojiFiles(known, key: key, entities: entities, peer: peer, source: source, sentAt: sentAt, page: page, vault: vault)
        }
        guard !missing.isEmpty, let account else { return }
        let current = options
        let rule = current.resolved(.chat(key.peer, source))
        let allowNetwork = current.download && connection.map { rule.allowsFetch(.sticker, on: $0, bytes: 1) } == true
        guard emojiRequests.begin(key, version: entities, network: allowNetwork) else { return }
        let result = allowNetwork
            ? _internal_resolveInlineStickers(postbox: account.postbox, network: account.network, fileIds: missing)
            : _internal_resolveInlineStickersLocal(postbox: account.postbox, fileIds: missing)
        let token = MetaDisposable()
        emojiLookup.add(token)
        token.set((result |> take(1)).start(next: { [weak self, weak vault, weak token] files in
            self?.queue.async { [weak self, weak vault, weak token] in
                guard let self, let token else { return }
                self.emojiLookup.remove(token)
                guard let vault, self.storage === vault, self.options.includes(key.peer, kind: source) else { return }
                self.saveEmojiFiles(Array(files.values), key: key, entities: entities, peer: peer, source: source,
                    sentAt: sentAt, page: page, vault: vault)
            }
        }))
    }

    private func saveEmojiFiles(_ files: [TelegramMediaFile], key: AvaMessageKey, entities: Data, peer: PeerId,
                                source: AvaChatKind, sentAt: Int32, page: Bool, vault: AvaVault) {
        guard let version = vault.record(key)?.versions.last(where: { $0.entities == entities }),
              options.resolved(.chat(key.peer, source)).saveText != false else { return }
        let jobs: [Job] = files.compactMap { file in
            guard file.isCustomEmoji else { return nil }
            let fileId = file.fileId.id
            var alt = "✨", premium = true, singleColor = false
            var width: Int32 = 100, height: Int32 = 100
            for field in file.attributes {
                switch field {
                case let .CustomEmoji(isPremium, isSingleColor, text, _):
                    alt = text
                    premium = isPremium
                    singleColor = isSingleColor || file.isCustomTemplateEmoji
                case let .ImageSize(size): width = size.width; height = size.height
                default: break
                }
            }
            let existing = version.emojiFiles?.first(where: { $0.emojiFileId == fileId })
            if existing?.isStored == true { return nil }
            let resource = file.resource
            let item = existing ?? AvaAttachment(resource: "emoji/\(fileId)", name: "emoji", kind: "Стикер",
                mimeType: file.mimeType, width: width, height: height, stickerEmoji: alt,
                tinyPreview: file.immediateThumbnailData, localId: Int64.random(in: 1 ... Int64.max),
                emojiFileId: fileId, emojiPremium: premium, emojiSingleColor: singleColor)
            let reference = AnyMediaReference.standalone(media: file).resourceReference(resource)
            return Job(id: key, peer: peer, reference: reference, contentType: MediaResourceUserContentType(file: file),
                       item: item, length: file.size ?? resource.size, source: source, sentAt: sentAt, page: page)
        }
        guard !jobs.isEmpty else { return }
        do {
            var changed = try vault.linkEmoji(key, entities: entities, files: jobs.map(\.item))
            for job in jobs {
                if let path = box.completedResourceStoragePath(job.reference.resource), let reader = MediaBoxContent.reader(path: path),
                   (try? store(job, reader: reader, vault: vault)) != nil {
                    changed = true
                    stopWatching(job.tag)
                } else {
                    if canFetch(job) { enqueue(job) }
                    observeDownload(job)
                }
            }
            if changed { notify() }
        } catch { emojiRequests.forget(key) }
    }

    private func store(_ job: Job, reader: MediaBoxFileReader, vault: AvaVault) throws {
        let current = options
        let rule = current.resolved(.chat(job.id.peer, job.source))
        let allowed = job.item.emojiFileId == nil ? rule.keeps(job.kind) : rule.saveText != false
        guard current.includes(job.id.peer, kind: job.source),
              job.opened ? current.allowViewOnce : allowed,
              vault.record(job.id)?.photoState == .held || reader.contentSize <= Int64(current.megabytes) * 1_048_576
        else { throw AvaVault.Failure.missing }
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < reader.contentSize + 64 * 1_048_576 { throw AvaVault.Failure.tooLarge }
        try vault.importMedia(job.id, resource: job.item.resource, length: reader.contentSize) { offset, count in
            var data = Data(count: count)
            let actual = data.withUnsafeMutableBytes { reader.read($0.baseAddress!, count: count, at: offset) }
            return actual == count ? data : nil
        }
    }

    /// Listen to a bounded set of visible attachments without starting a download.
    /// This also picks up an older or larger file the user chooses to fetch in Telegram.
    private func observeDownload(_ job: Job) {
        let tag = job.tag
        guard watching[tag] == nil, !downloads.contains(tag),
              (job.length ?? 1) <= AvaVault.maxFileSize else { return }
        while watchOrder.count >= 72 { stopWatching(watchOrder[0]) }
        let token = MetaDisposable()
        watching[tag] = (token, job)
        watchOrder.append(tag)
        token.set((box.resourceData(job.reference.resource) |> filter { $0.complete } |> take(1)).start(next: { [weak self, weak token] data in
            let reader = MediaBoxContent.reader(path: data.storagePath)
            self?.queue.async { [weak self, weak token] in
                guard let self, let token, self.watching[tag]?.token === token else { return }
                self.stopWatching(tag)
                guard let reader, let vault = self.storage,
                      (try? self.store(job, reader: reader, vault: vault)) != nil else { return }
                try? self.trim(vault)
                self.notify()
            }
        }))
        queue.asyncAfter(deadline: .now() + 300) { [weak self, weak token] in
            if let self, let token, self.watching[tag]?.token === token { self.stopWatching(tag) }
        }
    }

    private func stopWatching(_ tag: String) {
        watching.removeValue(forKey: tag)?.token.dispose()
        watchOrder.removeAll { $0 == tag }
    }

    private func canFetch(_ job: Job) -> Bool {
        guard let row = storage?.record(job.id) else { return false }
        return options.permitsDownload(job.item, in: row, source: job.source, length: job.length, on: connection,
            opened: job.opened, showingPage: job.page, age: Date().timeIntervalSince1970 - Double(job.sentAt))
    }

    /// Check the new network before starting the next transfer and cancel any
    /// active archive fetch that would now violate a cellular or Wi-Fi rule.
    private func networkChanged(_ next: AvaTransfer?) {
        guard next != connection else { return }
        connection = next
        observed.removeAll()
        // A cell first displayed without an internet connection may never
        // be laid out again. Retry the bounded set of recent lookups here.
        if next != nil, let vault = storage, !isLocked {
            for key in emojiRequests.keys {
                guard let row = vault.record(key), !row.viewOnce, let source = row.chatKind,
                      options.includes(key.peer, kind: source), let entities = row.latest.entities,
                      options.resolved(.chat(key.peer, source)).saveText != false else { continue }
                preserveEmoji(key: key, entities: entities, peer: PeerId(key.peer), source: source,
                              sentAt: row.sentAt, associated: [:], page: true, vault: vault)
            }
        }
        let obsolete = downloads.running.values.filter { !canFetch($0) }
        for job in obsolete {
            downloads.finish(job.tag)
            active.removeValue(forKey: job.tag)?.dispose()
            observeDownload(job)
        }
        if next != nil, !isLocked {
            // Known emoji documents and photos may have been observed while
            // offline. Retry only still-referenced jobs in the bounded watch list.
            let waiting = watchOrder.compactMap { watching[$0]?.job }
            for job in waiting where canFetch(job) { enqueue(job) }
        }
        pump()
    }

    private func enqueue(_ job: Job) {
        guard downloads.submit(job) else { return }
        stopWatching(job.tag)
        pump()
    }

    private func pump() {
        while let job = downloads.startNext() {
            guard canFetch(job) else {
                downloads.finish(job.tag)
                observeDownload(job)
                continue
            }
            let task = DisposableSet()
            active[job.tag] = task
            task.add(box.keepResource(id: job.reference.resource.id).start())
            let finish: (MediaBoxFileReader?) -> Void = { [weak self, weak task] reader in
                self?.queue.async { [weak self, weak task] in
                    guard let self, let task, self.active[job.tag] === task else { return }
                    self.active[job.tag] = nil
                    let current = self.downloads.finish(job.tag) ?? job
                    task.dispose()
                    if let reader, let vault = self.storage, (try? self.store(current, reader: reader, vault: vault)) != nil {
                        try? self.trim(vault)
                        self.notify()
                    } else if let saved = self.storage?.record(job.id), saved.resources[job.item.resource] == nil {
                        // Gallery downloads and archive requests are independent. If the
                        // latter fails, the former can still supply the complete bytes.
                        self.observeDownload(current)
                    }
                    self.pump()
                }
            }
            task.add((box.resourceData(job.reference.resource) |> filter { $0.complete } |> take(1)).start(next: { data in
                finish(MediaBoxContent.reader(path: data.storagePath))
            }))
            task.add(fetchedMediaResource(mediaBox: box, userLocation: .peer(job.peer), userContentType: job.contentType,
                                          reference: job.reference).start(error: { _ in finish(nil) }))
            queue.asyncAfter(deadline: .now() + Double(AvaLiveRules.current[.downloadTimeout])) { finish(nil) }
        }
    }

    private func cancelDownloads() {
        emojiLookup.dispose()
        emojiLookup = DisposableSet()
        emojiRequests.removeAll()
        for watched in watching.values { watched.token.dispose() }
        watching.removeAll()
        watchOrder.removeAll()
        downloads.removeAll()
        for task in active.values { task.dispose() }
        active.removeAll()
    }

    private func trim(_ vault: AvaVault, force: Bool = false) throws {
        let current = options
        let now = Date()
        guard force || vault.rollingBytes > Int64(current.megabytes) * 1024 * 1024 || vault.rollingCount > AvaVault.limitCount ||
              now.timeIntervalSince(lastTrim) > 3600 else { return }
        try vault.trim(options: current, now: now)
        _ = historyKeys.swap(vault.historyKeys)
        for id in Array(previewFolders.keys) where vault.record(id) == nil { removePreviews(id) }
        lastTrim = now
    }

    private func notify(immediate: Bool = false) {
        // A deletion changes the visible timeline. Deliver it at once so the row
        // does not vanish for the debounce interval used by passive cache updates.
        if immediate {
            notificationPending = false
            DispatchQueue.main.async { NotificationCenter.default.post(name: .avaArchiveChanged, object: self) }
            return
        }
        guard !notificationPending else { return }
        notificationPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(AvaLiveRules.current[.archiveRefreshMillis])) { [weak self] in
            guard let self, self.notificationPending else { return }
            self.notificationPending = false
            DispatchQueue.main.async { NotificationCenter.default.post(name: .avaArchiveChanged, object: self) }
        }
    }

    /// Postbox publishes the live view just before the transaction commits.
    /// A subsequent read is an ordering point: the observer has already enqueued
    /// the preimages on our serial queue. Publish their replacements before the
    /// matching live view. A locked store or slow disk must never block the UI.
    public func afterHistoryCommit(peer: PeerId) -> Signal<Void, NoError> {
        guard let account, options.enabled, options.showDeleted, options.chats[peer.toInt64()] != false else {
            return .single(())
        }
        let ordered = account.postbox.transaction { _ -> Void in }
        |> mapToSignal { [weak self] _ -> Signal<Void, NoError> in
            guard let self else { return .single(()) }
            return Signal { [weak self] subscriber in
                guard let self else {
                    subscriber.putNext(())
                    subscriber.putCompletion()
                    return EmptyDisposable
                }
                self.queue.async {
                    self.committedPages.putNext((peer, self.deletedSnapshot(peer: peer)))
                    subscriber.putNext(())
                    subscriber.putCompletion()
                }
                return EmptyDisposable
            }
        }
        return ordered |> deliverOnMainQueue |> timeout(0.35, queue: .mainQueue(), alternate: .single(()))
    }

    private func deletedSnapshot(peer: PeerId) -> [AvaRecord] {
        let options = self.options
        guard options.enabled, options.showDeleted, options.chats[peer.toInt64()] != false,
              FileManager.default.fileExists(atPath: self.root.path), let storage = try? self.vault() else { return [] }
        try? self.trim(storage)
        return storage.deleted(peer: peer.toInt64(), options: options)
    }

    /// The projected messages never go back to Postbox.
    public func deletedHistory(peer: PeerId) -> Signal<[AvaRecord], NoError> {
        return Signal<[AvaRecord], NoError> { [weak self] subscriber in
            subscriber.putNext([])
            guard let self else { return EmptyDisposable }
            let refresh: () -> Void = { [weak self] in
                self?.queue.async { [weak self] in
                    subscriber.putNext(self?.deletedSnapshot(peer: peer) ?? [])
                }
            }
            let center = NotificationCenter.default
            let token = center.addObserver(forName: .avaArchiveChanged, object: nil, queue: nil) { [weak self] note in
                if let self, note.object as? AvaArchive === self { refresh() }
            }
            let commits = self.committedPages.signal().start(next: { changed, rows in
                if changed == peer { subscriber.putNext(rows) }
            })
            refresh()
            return ActionDisposable {
                commits.dispose()
                center.removeObserver(token)
            }
        } |> distinctUntilChanged
    }

    public func hasHistory(for id: MessageId) -> Bool {
        historyKeys.with { $0.contains(Self.key(id)) }
    }

    /// Read one row on the vault queue, never scan a whole chat for a context menu.
    public func record(for id: MessageId, completion: @escaping (AvaRecord?) -> Void) {
        lookup(Self.key(id), completion: completion)
    }

    public func lookup(_ key: AvaMessageKey, completion: @escaping (AvaRecord?) -> Void) {
        queue.async {
            let value = try? self.vault().record(key)
            DispatchQueue.main.async { completion(value) }
        }
    }

    /// One-time photos use the durable archive path, not this ordinary file
    /// path. It must not be possible to export a paid or expired resource.
    public func downloadable(_ message: Message, cache: CachedPeerData?) -> AvaAttachment? {
        if shouldHoldPhoto(message, cache: cache) {
            return Self.jobs(for: message, displayedImage: nil).first(where: { $0.kind == .photo })?.item
        }
        let id = message.id.peerId
        let config = options.privacy
        guard config.manualExports != false, message.avaDeleted == nil,
              !id.isVerificationCodes, !id.isTelegramNotifications, !id.isReplies, id.toInt64() != 333000,
              !Namespaces.Message.allNonRegular.contains(message.id.namespace),
              !message.hasMediaViewTimer, message.minAutoremoveOrClearTimeout != viewOnceTimeout,
              !message.media.contains(where: { $0 is TelegramMediaAction || $0 is TelegramMediaPaidContent || $0 is TelegramMediaExpiredContent }),
              config.protectedFiles == true || (!message.isCopyProtected() && !Self.isProtected(peer: message.peers[id], cache: cache))
        else { return nil }
        return Self.jobs(for: message, displayedImage: nil).first?.item
    }

    private static func safeFileName(_ original: String) -> String {
        let name = (original as NSString).lastPathComponent
        return name.isEmpty || name.hasPrefix(".") || name.utf8.count > 190 || name.rangeOfCharacter(from: .controlCharacters) != nil
            ? "Файл.bin" : name
    }

    /// Keep Telegram's complete resource while streaming its bytes in bounded
    /// chunks. No permanent vault entry is created by a manual transfer.
    public func exportOriginal(_ message: Message, cache: CachedPeerData?, completion: @escaping (Result<URL, Error>) -> Void) -> Disposable {
        if shouldHoldPhoto(message, cache: cache) {
            let cancelled = Atomic<Bool>(value: false)
            savePhoto(message, cache: cache) { [weak self] ready in
                guard !cancelled.with({ $0 }) else { return }
                guard let self, ready else { completion(.failure(AvaVault.Failure.missing)); return }
                self.exportOpened(message.id, completion: completion)
            }
            return ActionDisposable { _ = cancelled.swap(true) }
        }
        guard let item = downloadable(message, cache: cache),
              let job = Self.jobs(for: message, displayedImage: nil).first(where: { $0.item.resource == item.resource }) else {
            DispatchQueue.main.async { completion(.failure(AvaVault.Failure.missing)) }
            return EmptyDisposable
        }
        let epoch = exportGeneration.with { $0 }
        let stopped = Atomic<Bool>(value: false)
        let accepted = Atomic<Bool>(value: false)
        let task = DisposableSet()
        let folder = previewRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(Self.safeFileName(item.name))
        let finish: (MediaBoxFileReader?) -> Void = { [weak self, weak task] reader in
            guard let self, let task, !accepted.swap(true) else { return }
            self.exportQueue.async {
                defer { task.dispose() }
                let fm = FileManager.default
                func valid() -> Bool {
                    !stopped.with { $0 } && self.exportGeneration.with { $0 } == epoch
                }
                let result = Result<URL, Error> {
                    guard valid(), let reader, reader.contentSize > 0 else { throw AvaVault.Failure.missing }
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    #if os(iOS)
                    try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
                    #endif
                    if let space = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                       Int64(space) < reader.contentSize + 64 * 1_048_576 { throw AvaVault.Failure.tooLarge }
                    guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw AvaVault.Failure.invalid }
                    let file = try FileHandle(forWritingTo: url)
                    defer { try? file.close() }
                    var offset: Int64 = 0
                    while offset < reader.contentSize {
                        guard valid() else { throw AvaVault.Failure.missing }
                        let count = Int(min(reader.contentSize - offset, 512 * 1024))
                        var data = Data(count: count)
                        let read = data.withUnsafeMutableBytes { reader.read($0.baseAddress!, count: count, at: offset) }
                        guard read == count else { throw AvaVault.Failure.truncated }
                        try file.write(contentsOf: data)
                        offset += Int64(count)
                    }
                    try file.close()
                    return url
                }
                if case .failure = result { try? fm.removeItem(at: folder) }
                DispatchQueue.main.async {
                    if stopped.with({ $0 }) || self.exportGeneration.with({ $0 }) != epoch {
                        try? fm.removeItem(at: folder)
                        if !stopped.with({ $0 }) { completion(.failure(AvaVault.Failure.missing)) }
                    } else { completion(result) }
                }
            }
        }
        let resource = job.reference.resource
        task.add(box.keepResource(id: resource.id).start())
        if let path = box.completedResourceStoragePath(resource), let reader = MediaBoxContent.reader(path: path) {
            finish(reader)
        } else {
            task.add((box.resourceData(resource) |> filter { $0.complete } |> take(1)).start(next: { data in
                finish(MediaBoxContent.reader(path: data.storagePath))
            }))
            task.add(fetchedMediaResource(mediaBox: box, userLocation: .peer(job.peer), userContentType: job.contentType,
                                          reference: job.reference).start(error: { _ in finish(nil) }))
            exportQueue.asyncAfter(deadline: .now() + 1800) { finish(nil) }
        }
        return ActionDisposable {
            _ = stopped.swap(true)
            task.dispose()
        }
    }

    /// The gallery may become visible before its largest image has finished loading.
    /// A short, bounded wait happens only after the user picks a destination.
    public func exportOpened(_ id: MessageId, completion: @escaping (Result<URL, Error>) -> Void) {
        let deadline = DispatchTime.now() + 90.0
        waitForOpened(Self.key(id), deadline: deadline, completion: completion)
    }

    private func waitForOpened(_ key: AvaMessageKey, deadline: DispatchTime, completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            guard self.options.enabled, self.options.allowViewOnce, self.options.chats[key.peer] != false,
                  let row = self.storage?.record(key), row.viewOnce, let item = row.latest.attachments.first else {
                DispatchQueue.main.async { completion(.failure(AvaVault.Failure.missing)) }
                return
            }
            if item.isStored {
                self.export(key, item: item, completion: completion)
            } else if DispatchTime.now() < deadline {
                self.queue.asyncAfter(deadline: .now() + 0.25) {
                    self.waitForOpened(key, deadline: deadline, completion: completion)
                }
            } else {
                DispatchQueue.main.async { completion(.failure(AvaVault.Failure.missing)) }
            }
        }
    }

    public func list(peer: Int64?, completion: @escaping (Result<[AvaRecord], Error>) -> Void) {
        queue.async {
            let result = Result<[AvaRecord], Error> {
                let vault = try self.vault()
                try self.trim(vault)
                return vault.list(peer: peer)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    public func mediaInventory(peer: Int64?, completion: @escaping (Result<AvaStorageSnapshot, Error>) -> Void) {
        queue.async {
            let result = Result { try self.vault().mediaInventory(peer: peer) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    public func removeMedia(_ snapshot: AvaStorageSnapshot, kinds: Set<AvaMediaKind>,
                            completion: @escaping (Result<AvaStorageAmount, Error>) -> Void) {
        queue.async {
            let result = Result {
                try self.vault().removeMedia(snapshot, kinds: kinds) { key, resources in
                    self.downloads.cancelPending { $0.id == key && resources.contains($0.item.resource) }
                    for resource in resources {
                        let tag = key.raw + "/" + resource
                        self.stopWatching(tag)
                        self.active.removeValue(forKey: tag)?.dispose()
                        self.downloads.finish(tag)
                    }
                    self.removePreviews(key)
                }
            }
            self.pump()
            self.notify()
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func removePreviews(_ key: AvaMessageKey) {
        if let folder = previewFolders.removeValue(forKey: key) { try? FileManager.default.removeItem(at: folder) }
    }

    public func erase(_ key: AvaMessageKey, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            let result = Result<Void, Error> {
                try self.vault().erase(key)
                _ = self.historyKeys.swap(self.storage?.historyKeys ?? [])
                self.downloads.cancelPending { $0.id == key }
                self.emojiRequests.forget(key)
                for tag in Array(self.active.keys) where tag.hasPrefix(key.raw + "/") {
                    self.active.removeValue(forKey: tag)?.dispose()
                    self.downloads.finish(tag)
                }
                for tag in self.watchOrder where tag.hasPrefix(key.raw + "/") { self.stopWatching(tag) }
                self.pump()
                self.observed[key] = nil
                self.removePreviews(key)
                self.notify()
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    public func clear(peer: Int64?, completion: @escaping (Result<Void, Error>) -> Void) {
        _ = exportGeneration.modify { $0 &+ 1 }
        queue.async {
            self.cancelDownloads()
            let result = Result<Void, Error> {
                if let peer {
                    let vault = try self.vault()
                    for row in vault.list(peer: peer) {
                        try vault.erase(row.key)
                        self.removePreviews(row.key)
                    }
                } else {
                    self.previewFolders.removeAll()
                    self.storage = nil
                    if FileManager.default.fileExists(atPath: self.root.path) {
                        try FileManager.default.removeItem(at: self.root)
                    }
                    try AvaDeviceSecrets.delete(self.keyName)
                    try? FileManager.default.removeItem(at: self.previewRoot)
                }
                _ = self.historyKeys.swap(self.storage?.historyKeys ?? [])
                self.notify()
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    public func export(_ id: AvaMessageKey, item: AvaAttachment, completion: @escaping (Result<URL, Error>) -> Void) {
        exportForRendering(id, item: item) { result in DispatchQueue.main.async { completion(result) } }
    }

    func exportForRendering(_ id: AvaMessageKey, item: AvaAttachment, completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            let safe = Self.safeFileName(item.name)
            let scope = self.previewFolders[id] ?? self.previewRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            self.previewFolders[id] = scope
            let folder = scope.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let result = Result<URL, Error> {
                let url = folder.appendingPathComponent(safe)
                try self.vault().exportMedia(id, resource: item.resource, to: url)
                return url
            }
            completion(result)
        }
    }
}

/// A selection scoped to one composer. Neither a server draft nor a Postbox
/// message can carry the archived source. The sender consumes it before enqueue.
public final class AvaDeletedReply: Equatable {
    public let message: Message
    let record: AvaRecord
    // Freeze the selected format while the user is composing this reply.
    let rules = AvaLiveRules.current
    private let epoch: UInt64

    public static func canPrepare(message: Message, account: Account) -> Bool {
        guard let marker = message.avaDeleted, let row = marker.record, let archive = marker.archive,
              row.key.namespace == Namespaces.Message.Cloud, row.key.number > 0,
              message.id.namespace == Namespaces.Message.Local, message.id.id == (Int32.min &+ row.key.number),
              message.id.peerId.toInt64() == row.key.peer, message.id.peerId.namespace != Namespaces.Peer.SecretChat,
              row.thread == message.threadId, row.removedAt != nil, !row.versions.isEmpty,
              !row.viewOnce, row.chatKind != .secret, !message.isCopyProtected(),
              archive.replyEpoch(for: account) != nil else { return false }
        let kind = row.chatKind ?? AvaArchive.chatKind(message.id.peerId, peer: message.peers[message.id.peerId])
        return archive.options.includes(row.key.peer, kind: kind)
    }

    public init?(message: Message, account: Account) {
        guard Self.canPrepare(message: message, account: account), let marker = message.avaDeleted,
              let record = marker.record, let epoch = marker.archive?.replyEpoch(for: account) else { return nil }
        self.message = message
        self.record = record
        self.epoch = epoch
    }

    public func isCurrent(account: Account, peerId: PeerId) -> Bool {
        message.id.peerId == peerId && message.avaDeleted?.archive?.replyEpoch(for: account) == epoch
            && Self.canPrepare(message: message, account: account)
    }

    public static func == (lhs: AvaDeletedReply, rhs: AvaDeletedReply) -> Bool {
        lhs === rhs || (lhs.message.id == rhs.message.id && lhs.message.stableVersion == rhs.message.stableVersion
            && lhs.epoch == rhs.epoch && lhs.message.avaDeleted?.archive === rhs.message.avaDeleted?.archive)
    }
}

/// Ephemeral display marker. No archive data can be serialized into Telegram's database.
public final class AvaDeletedMessageAttribute: MessageAttribute {
    public let record: AvaRecord?
    public weak var archive: AvaArchive?
    public let associatedPeerIds: [PeerId] = []

    public init(record: AvaRecord, archive: AvaArchive) {
        self.record = record
        self.archive = archive
    }

    public func restoreInlineEmojiIfNeeded(in message: Message) {
        guard let record, !record.viewOnce, record.latest.entities != nil,
              record.key.peer == message.id.peerId.toInt64() else { return }
        let id = message.id.peerId
        archive?.restoreEmoji(record.key, peer: id, fallback: AvaArchive.chatKind(id, peer: message.peers[id]))
    }

    public init(decoder: PostboxDecoder) { self.record = nil }
    public func encode(_ encoder: PostboxEncoder) {}
}

public extension Message {
    var avaDeleted: AvaDeletedMessageAttribute? {
        for attribute in attributes {
            if let marker = attribute as? AvaDeletedMessageAttribute { return marker }
        }
        return nil
    }
}
