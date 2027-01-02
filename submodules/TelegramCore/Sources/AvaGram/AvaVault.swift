import CryptoKit
import Foundation

/// A full local identity. The namespace and peer are both required, even when two numeric message IDs match.
public struct AvaMessageKey: Codable, Hashable, Sendable {
    public let peer: Int64
    public let namespace: Int32
    public let number: Int32

    var raw: String { "\(peer)/\(namespace)/\(number)" }
}

/// Suppress repeated lookups caused by cell reuse without losing a second
/// edit, a change of network, or a retry after the first lookup was offline.
struct AvaEmojiRequests {
    private struct Entry {
        let version: Data
        let date: Date
        let network: Bool
    }
    private var entries: [AvaMessageKey: Entry] = [:]
    static let capacity = 192

    mutating func begin(_ key: AvaMessageKey, version: Data, network: Bool, now: Date = Date()) -> Bool {
        if let prior = entries[key], prior.version == version, prior.network == network,
           (0.0 ..< 30.0).contains(now.timeIntervalSince(prior.date)) { return false }
        if entries.count >= Self.capacity, entries[key] == nil,
           let oldest = entries.min(by: { $0.value.date < $1.value.date }) {
            entries.removeValue(forKey: oldest.key)
        }
        entries[key] = Entry(version: version, date: now, network: network)
        return true
    }

    mutating func forget(_ key: AvaMessageKey) { entries[key] = nil }
    mutating func removeAll() { entries.removeAll() }
    var keys: [AvaMessageKey] { Array(entries.keys) }
}

/// The two camera feeds share one video. The unrounded duration and event
/// timeline tell Telegram which parts to display, at which times and in which shape.
struct AvaRoundVideoLayout: Codable, Equatable, Sendable {
    let seconds: Double
    let timeline: Data
}

public struct AvaAttachment: Codable, Equatable, Sendable {
    public let resource: String
    public let name: String
    public let kind: String
    public var bytes: Int64?
    public var duration: Int?
    public var mimeType: String?
    public var width: Int32?
    public var height: Int32?
    public var waveform: Data?
    public var artist: String?
    public var title: String?
    public var stickerEmoji: String?
    public var tinyPreview: Data?
    public var localId: Int64?
    public var emojiFileId: Int64?
    public var emojiPremium: Bool?
    public var emojiSingleColor: Bool?
    var roundLayout: AvaRoundVideoLayout?
    public var durationText: String? {
        guard let duration, duration > 0 else { return nil }
        return String(format: "%d:%02d", duration / 60, duration % 60)
    }
    public var isStored: Bool { bytes != nil }
}

public struct AvaRevision: Codable, Equatable, Sendable {
    public let text: String
    public let editedAt: Int32
    public var attachments: [AvaAttachment]
    public var entities: Data?
    // Inline emoji are text resources. Keep them out of the media gallery,
    // message attachment count, download menu and document/album layout.
    public var emojiFiles: [AvaAttachment]?
    var allResources: [AvaAttachment] { attachments + (emojiFiles ?? []) }

    mutating func setBytes(_ value: Int64?, resource: String) {
        for index in attachments.indices where attachments[index].resource == resource {
            attachments[index].bytes = value
        }
        if var emojiFiles {
            for index in emojiFiles.indices where emojiFiles[index].resource == resource { emojiFiles[index].bytes = value }
            self.emojiFiles = emojiFiles
        }
    }
}

public enum AvaPhotoState: String, Codable, Equatable, Sendable {
    case held, reported
}

public struct AvaRecord: Codable, Equatable, Sendable {
    public let key: AvaMessageKey
    public let chat: String
    public let sender: String
    public let sentAt: Int32
    public let group: Int64?
    public let viewOnce: Bool
    public var versions: [AvaRevision]
    public var removedAt: Date?
    public var capturedAt: Date
    // Optional fields keep pre-timeline records readable after an app update.
    public var incoming: Bool?
    public var authorId: Int64?
    public var thread: Int64?
    public var originalStableId: UInt32?
    public var originalStableVersion: UInt32?
    public var chatKind: AvaChatKind?
    // Explicitly kept one-time photos have a separate lifetime from the rolling
    // history cache. Reporting a view must not remove or unpin the local file.
    public var photoState: AvaPhotoState?
    // Absent in older archives. A passive MediaBox cache hit or delayed
    // download must not restore a file that was explicitly removed.
    var clearedResources: Set<String>?

    public func wasCleared(_ resource: String) -> Bool {
        clearedResources?.contains(resource) == true
    }

    public var keptPhoto: Bool {
        viewOnce && photoState != nil && latest.attachments.contains(where: { $0.kind == "Фото" && $0.isStored })
    }

    /// Never pass a one-time thumbnail, filename or caption to a chat cell.
    /// The actual row will be looked up again after archive authentication.
    var concealedCopy: AvaRecord {
        guard viewOnce else { return self }
        var copy = self
        // The server can remove this row while the app is suspended. Live ids
        // take precedence and suppress the link until the original is gone.
        copy.removedAt = removedAt ?? capturedAt
        let kind = latest.attachments.first?.kind ?? "Медиа"
        let label = latest.attachments.first?.isStored == true ? "Открыть архив" : "Проверить загрузку"
        copy.versions = [AvaRevision(text: kind + " · " + label, editedAt: latest.editedAt, attachments: [])]
        return copy
    }

    public var latest: AvaRevision { versions[versions.count - 1] }
    public var statusDate: Date { removedAt ?? capturedAt }
    public var isEdited: Bool { versions.count > 1 }

    /// Carry forward only documents actually referenced by the replacement.
    /// This also protects their bytes when edit history is switched off.
    func reusableEmoji(_ ids: Set<Int64>) -> [AvaAttachment]? {
        guard !ids.isEmpty else { return nil }
        var missing = ids
        var result: [AvaAttachment] = []
        for revision in versions.reversed() {
            for file in revision.emojiFiles ?? [] {
                guard let id = file.emojiFileId, missing.remove(id) != nil else { continue }
                result.append(file)
            }
            if missing.isEmpty { break }
        }
        return result.isEmpty ? nil : result
    }

    /// The same media can appear in more than one text edit. It is stored only once.
    var resources: [String: Int64] {
        var sizes: [String: Int64] = [:]
        for version in versions {
            for item in version.allResources {
                if let bytes = item.bytes { sizes[item.resource] = bytes }
            }
        }
        return sizes
    }
}

/// Supergroups and broadcast channels share a Telegram namespace, but have different defaults.
public enum AvaChatKind: String, Codable, Sendable {
    case personal, group, channel, secret, unavailable
}

public struct AvaArchiveOptions: Codable, Equatable, Sendable {
    public var enabled = true
    public var inlineDeleted: Bool?
    public var showDeleted: Bool { inlineDeleted ?? true }
    // nil is also the migration path for previously installed builds.
    public var personal: Bool?
    public var includePersonal: Bool { personal ?? true }
    public var groups: Bool?
    public var channels: Bool?
    public var includeGroups: Bool { groups ?? true }
    public var includeChannels: Bool { channels ?? true }
    public var download = true
    public var backgroundFeeds: Bool?
    public var downloadBackgroundFeeds: Bool { backgroundFeeds ?? false }
    public var allowViewOnce = false
    public var viewOnceChoiceMade: Bool?
    public var shouldOfferViewOnce: Bool { enabled && !allowViewOnce && viewOnceChoiceMade != true }
    public var allowSecretScreenshots = false
    public var lock = true
    public var days = 30
    public var megabytes = 1024
    public var chats: [Int64: Bool] = [:]
    public var advancedPrivacy: AvaPrivacy?
    public var mediaRule: AvaMediaRule?
    public var sourceRules: [String: AvaMediaRule]?
    public var chatRules: [Int64: AvaMediaRule]?
    public var exceptionKinds: [Int64: AvaChatKind]?

    public init() {}

    public func includes(_ peer: Int64, kind: AvaChatKind) -> Bool {
        guard enabled, kind != .unavailable else { return false }
        if let explicit = chats[peer] { return explicit }
        switch kind {
        case .personal: return includePersonal
        case .group: return includeGroups
        case .channel: return includeChannels
        case .secret, .unavailable: return false
        }
    }

    /// Expanding scope, opting into one-time media or changing a purely visual
    /// preference must not abandon an unrelated file already in flight.
    func restrictsDownloads(comparedTo old: AvaArchiveOptions) -> Bool {
        if !enabled || (old.download && !download) || (old.allowViewOnce && !allowViewOnce)
            || (old.includeGroups && !includeGroups) || (old.includeChannels && !includeChannels)
            || (old.downloadBackgroundFeeds && !downloadBackgroundFeeds) { return true }
        if (old.canHoldPhoto && !canHoldPhoto) || (old.privacy.fetchOncePhotos == true && privacy.fetchOncePhotos != true)
            || (old.includePersonal && !includePersonal) || (old.privacy.protectedArchive == true && privacy.protectedArchive != true)
            || chats.contains(where: { !$0.value && old.chats[$0.key] != false })
            || old.chats.contains(where: { $0.value && chats[$0.key] == nil }) { return true }
        for kind in [AvaChatKind.personal, .group, .channel, .secret] {
            let scope = AvaRuleScope.source(kind)
            if resolved(scope).restricts(old.resolved(scope)) { return true }
        }
        for peer in exceptionPeers.union(old.exceptionPeers) {
            let kind = exceptionKinds?[peer] ?? old.exceptionKinds?[peer] ?? .personal
            let scope = AvaRuleScope.chat(peer, kind)
            if resolved(scope).restricts(old.resolved(scope)) { return true }
        }
        return false
    }

    /// Downloading every new item in an unread broadcast channel is opt-in. Files
    /// Telegram already downloaded are always eligible for a local copy.
    public func shouldFetch(kind: AvaChatKind, showingPage: Bool, age: TimeInterval) -> Bool {
        guard enabled, download, kind != .unavailable else { return false }
        return resolved(.source(kind)).shouldFetch(showingPage: showingPage, age: age)
    }
}

public protocol AvaArchiveAccess: AnyObject {
    var options: AvaArchiveOptions { get }
    func setOptions(_ options: AvaArchiveOptions)
    func list(peer: Int64?, completion: @escaping (Result<[AvaRecord], Error>) -> Void)
    func mediaInventory(peer: Int64?, completion: @escaping (Result<AvaStorageSnapshot, Error>) -> Void)
    func removeMedia(_ snapshot: AvaStorageSnapshot, kinds: Set<AvaMediaKind>,
                     completion: @escaping (Result<AvaStorageAmount, Error>) -> Void)
    func lookup(_ key: AvaMessageKey, completion: @escaping (AvaRecord?) -> Void)
    func clear(peer: Int64?, completion: @escaping (Result<Void, Error>) -> Void)
    func erase(_ key: AvaMessageKey, completion: @escaping (Result<Void, Error>) -> Void)
    func export(_ id: AvaMessageKey, item: AvaAttachment, completion: @escaping (Result<URL, Error>) -> Void)
}

public extension AvaArchiveAccess {
    func lookup(_ key: AvaMessageKey, completion: @escaping (AvaRecord?) -> Void) {
        list(peer: key.peer) { result in completion((try? result.get())?.first { $0.key == key }) }
    }
}

public extension Notification.Name {
    static let avaArchiveChanged = Notification.Name("AvaGram.archiveChanged")
    static let avaPreferencesChanged = Notification.Name("AvaGram.preferencesChanged")
}

/// Access is serialized by AvaArchive. No filenames or indexes reveal message text, file names or chat IDs.
final class AvaVault {
    enum Failure: Error { case invalid, truncated, tooLarge, missing }
    private let root: URL
    private let inventoryOwner = UUID()
    private let key: SymmetricKey
    private let fm = FileManager.default
    private var rows: [AvaMessageKey: AvaRecord] = [:]
    private var attachmentsSize: Int64 = 0
    private var keptBytes: Int64 = 0
    private var keptCount = 0
    private var deletedKeys: [Int64: Set<AvaMessageKey>] = [:]

    private func index(_ row: AvaRecord) {
        if let old = rows[row.key], old.keptPhoto {
            keptCount -= 1
            keptBytes -= old.resources.values.reduce(0, +)
        }
        if row.keptPhoto {
            keptCount += 1
            keptBytes += row.resources.values.reduce(0, +)
        }
        rows[row.key] = row
        if row.removedAt != nil || row.viewOnce {
            deletedKeys[row.key.peer, default: []].insert(row.key)
        }
    }

    func deleted(peer: Int64, options: AvaArchiveOptions? = nil) -> [AvaRecord] {
        guard let keys = deletedKeys[peer] else { return [] }
        return keys.compactMap { key -> AvaRecord? in
            guard let row = rows[key], !row.viewOnce || options?.allowViewOnce == true else { return nil }
            if let options, let kind = row.chatKind, !options.includes(peer, kind: kind) { return nil }
            return row.concealedCopy
        }.sorted {
            ($0.sentAt, $0.key.number) < ($1.sentAt, $1.key.number)
        }
    }
    private let chunkSize = 512 * 1024
    static let maxFileSize: Int64 = 4096 * 1024 * 1024
    static let limitCount = 20_000
    var count: Int { rows.count }
    var historyKeys: Set<AvaMessageKey> {
        Set(rows.values.compactMap { ($0.isEdited || $0.viewOnce) ? $0.key : nil })
    }
    var mediaBytes: Int64 { attachmentsSize }
    var rollingBytes: Int64 { attachmentsSize - keptBytes }
    var rollingCount: Int { count - keptCount }

    init(directory: URL, secret: Data) throws {
        guard secret.count == 32 else { throw Failure.invalid }
        self.root = directory
        self.key = SymmetricKey(data: secret)
        try makeProtectedDirectory(directory)
        let urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var referenced = Set<String>()
        var unreadableRecords = false
        for url in urls where url.pathExtension == "row" {
            // A damaged record must not hide intact chats. Propagate I/O errors
            // (including a locked device), but isolate malformed or unauthenticated data.
            let data = try Data(contentsOf: url)
            var row: AvaRecord
            do {
                let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(url.lastPathComponent.utf8))
                row = try JSONDecoder().decode(AvaRecord.self, from: plain)
                guard !row.versions.isEmpty, recordURL(row.key).lastPathComponent == url.lastPathComponent else { throw Failure.invalid }
            } catch {
                unreadableRecords = true
                continue
            }
            for i in row.versions.indices {
                for item in row.versions[i].allResources {
                    if item.isStored {
                        let blob = blobURL(row.key, resource: item.resource)
                        if fm.fileExists(atPath: blob.path) {
                            referenced.insert(blob.lastPathComponent)
                        } else {
                            row.versions[i].setBytes(nil, resource: item.resource)
                        }
                    }
                }
            }
            index(row)
            attachmentsSize += row.resources.values.reduce(0, +)
        }
        if unreadableRecords {
            // Don't treat a wrong key as an empty archive or remove data belonging to an unreadable row.
            guard !rows.isEmpty else { throw Failure.invalid }
            return
        }
        // A crash between publishing a blob and committing its metadata can leave an orphan.
        for url in urls where url.pathExtension == "partial" || (url.pathExtension == "blob" && !referenced.contains(url.lastPathComponent)) {
            try? fm.removeItem(at: url)
        }
    }

    private func makeProtectedDirectory(_ location: URL) throws {
        var location = location
        try fm.createDirectory(at: location, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: location.path)
        #endif
    }

    private func opaque(_ value: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key)).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
    }

    private func recordURL(_ id: AvaMessageKey) -> URL {
        root.appendingPathComponent(opaque("record/" + id.raw) + ".row")
    }

    private func blobURL(_ id: AvaMessageKey, resource: String) -> URL {
        root.appendingPathComponent(opaque("media/" + id.raw + "/" + resource) + ".blob")
    }

    private func persist(_ row: AvaRecord) throws {
        let url = recordURL(row.key)
        let plain = try JSONEncoder().encode(row)
        let box = try AES.GCM.seal(plain, using: key, authenticating: Data(url.lastPathComponent.utf8))
        guard let data = box.combined else { throw Failure.invalid }
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        if let old = rows[row.key] {
            let current = row.resources
            for (resource, bytes) in old.resources {
                if current[resource] == nil { try? fm.removeItem(at: blobURL(row.key, resource: resource)) }
                attachmentsSize -= bytes
            }
        }
        index(row)
        attachmentsSize += row.resources.values.reduce(0, +)
    }

    func record(_ id: AvaMessageKey) -> AvaRecord? { rows[id] }

    @discardableResult
    func capture(_ value: AvaRecord, keepRevisions: Bool = true) throws -> Bool {
        guard value.versions.count == 1 else { throw Failure.invalid }
        guard var row = rows[value.key] else {
            try persist(value)
            return true
        }
        // Reopening an older cached page must never resurrect a removed message or roll back an edit.
        if row.removedAt != nil || value.latest.editedAt < row.latest.editedAt || row.viewOnce != value.viewOnce { return false }
        // Postbox timestamps are whole seconds. A late view of the same stable
        // message must not undo the second of two quick edits.
        if let id = row.originalStableId, id == value.originalStableId,
           value.latest.editedAt == row.latest.editedAt, let previous = row.originalStableVersion,
           let next = value.originalStableVersion, next < previous { return false }
        // A late thumbnail or an older gallery representation must never
        // replace the already durable original or reset its receipt state.
        if row.keptPhoto { return false }
        let current = row.latest
        let becomingHeld = row.photoState == nil && value.photoState == .held
        if becomingHeld { row.photoState = .held }
        let routingChanged = becomingHeld || (value.thread != nil && value.thread != row.thread) || (value.chatKind != nil && row.chatKind != value.chatKind)
        if let kind = value.chatKind { row.chatKind = kind }
        if let thread = value.thread { row.thread = thread }
        if let author = value.authorId { row.authorId = author }
        if let incoming = value.incoming { row.incoming = incoming }
        row.originalStableId = value.originalStableId ?? row.originalStableId
        row.originalStableVersion = value.originalStableVersion ?? row.originalStableVersion
        var incoming = value.latest
        let saved = row.resources
        for index in incoming.attachments.indices {
            let key = incoming.attachments[index].resource
            incoming.attachments[index].bytes = saved[key]
            if row.wasCleared(key) {
                incoming.attachments[index].tinyPreview = nil
                incoming.attachments[index].waveform = nil
                incoming.attachments[index].roundLayout = nil
            }
            if let original = current.attachments.first(where: { $0.resource == key }) {
                incoming.attachments[index].localId = original.localId ?? incoming.attachments[index].localId
                if incoming.attachments[index].kind == "Кружок", incoming.attachments[index].roundLayout == nil, !row.wasCleared(key) {
                    incoming.attachments[index].roundLayout = original.roundLayout
                }
            }
        }
        if var files = incoming.emojiFiles {
            for index in files.indices {
                let key = files[index].resource
                files[index].bytes = saved[key]
                if let original = current.emojiFiles?.first(where: { $0.resource == key }) {
                    files[index].localId = original.localId ?? files[index].localId
                }
            }
            incoming.emojiFiles = files
        }
        if current.text == incoming.text && current.entities == incoming.entities && current.attachments.map(\.resource) == incoming.attachments.map(\.resource) {
            // Identical content can carry a newer server edit time. Persist that
            // boundary without adding a duplicate edit, dropping the local media
            // identity, or extending the retention period on a passive refresh.
            var merged = current.emojiFiles ?? []
            for item in incoming.emojiFiles ?? [] where !merged.contains(where: { $0.emojiFileId == item.emojiFileId }) {
                merged.append(item)
            }
            // A pre-upload copy can precede Telegram's display metadata. Enrich
            // the stored file in place, without inventing a text edit.
            var attachments = current.attachments
            for index in attachments.indices where attachments[index].kind == "Кружок" {
                if let layout = incoming.attachments[index].roundLayout {
                    attachments[index].roundLayout = layout
                    attachments[index].width = incoming.attachments[index].width ?? attachments[index].width
                    attachments[index].height = incoming.attachments[index].height ?? attachments[index].height
                }
            }
            guard routingChanged || incoming.editedAt > current.editedAt || attachments != current.attachments || merged.count != (current.emojiFiles?.count ?? 0) else { return false }
            row.versions[row.versions.count - 1] = AvaRevision(text: current.text, editedAt: incoming.editedAt,
                attachments: attachments, entities: current.entities, emojiFiles: merged.isEmpty ? nil : merged)
            try persist(row)
            return true
        }
        if keepRevisions {
            row.versions.append(incoming)
        } else {
            // Preserve any older versions explicitly kept before the rule changed,
            // but replace the current one and release superseded files.
            row.versions[row.versions.count - 1] = incoming
        }
        // Preserve the original and the latest 19 revisions, including their attachments.
        if row.versions.count > 20 { row.versions.removeSubrange(1 ..< row.versions.count - 19) }
        if let cleared = row.clearedResources {
            let kept = cleared.intersection(row.versions.flatMap { $0.attachments.map(\.resource) })
            row.clearedResources = kept.isEmpty ? nil : kept
        }
        row.capturedAt = value.capturedAt
        try persist(row)
        return true
    }

    /// Inline sticker metadata may arrive after an edit or after remote
    /// deletion. Update matching revisions in place without inventing an edit.
    func linkEmoji(_ id: AvaMessageKey, entities: Data, files: [AvaAttachment]) throws -> Bool {
        guard var row = rows[id], !row.viewOnce else { return false }
        let sizes = row.resources
        var changed = false
        for index in row.versions.indices where row.versions[index].entities == entities {
            var known = row.versions[index].emojiFiles ?? []
            for var file in files {
                guard let emojiId = file.emojiFileId, !known.contains(where: { $0.emojiFileId == emojiId }) else { continue }
                file.bytes = sizes[file.resource]
                known.append(file)
                changed = true
            }
            if !known.isEmpty { row.versions[index].emojiFiles = known }
        }
        if changed { try persist(row) }
        return changed
    }

    /// Read and authenticate the complete original on the vault queue before
    /// asking Telegram to consume the source. Never accept a thumbnail or an
    /// attachment whose metadata survived a missing/truncated file.
    func verifyHeldPhoto(_ id: AvaMessageKey) throws {
        guard let row = rows[id], row.keptPhoto, row.photoState == .held,
              let photo = row.latest.attachments.first(where: { $0.kind == "Фото" && $0.isStored }),
              let bytes = photo.bytes, bytes > 0 else { throw Failure.missing }
        try readMedia(id, resource: photo.resource, length: bytes) { _ in }
    }

    func photoReported(_ id: AvaMessageKey, at date: Date = Date()) throws {
        guard var row = rows[id], row.keptPhoto else { throw Failure.missing }
        guard row.photoState != .reported else { return }
        row.photoState = .reported
        row.removedAt = row.removedAt ?? date
        try persist(row)
    }

    func removed(_ id: AvaMessageKey, at date: Date = Date()) throws {
        guard var row = rows[id], row.removedAt == nil else { return }
        row.removedAt = date
        try persist(row)
    }

    private func additionalData(_ url: URL, _ length: Int64, _ offset: Int64) -> Data {
        Data("AvaGram/1/\(url.lastPathComponent)/\(length)/\(offset)".utf8)
    }

    /// Encrypt bounded chunks directly from MediaBox. A partial input is never marked as a saved attachment.
    func importMedia(_ id: AvaMessageKey, resource: String, length: Int64, read: (Int64, Int) throws -> Data?) throws {
        guard var row = rows[id], !row.wasCleared(resource),
              row.versions.contains(where: { $0.allResources.contains(where: { $0.resource == resource }) }) else { throw Failure.missing }
        if row.resources[resource] != nil { return }
        guard length > 0 && length <= Self.maxFileSize else { throw Failure.tooLarge }
        let url = blobURL(id, resource: resource)
        let tmp = root.appendingPathComponent(UUID().uuidString + ".partial")
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure.invalid }
        defer { if fm.fileExists(atPath: tmp.path) { try? fm.removeItem(at: tmp) } }
        let output = try FileHandle(forWritingTo: tmp)
        defer { try? output.close() }
        var offset: Int64 = 0
        while offset < length {
            let size = min(chunkSize, Int(length - offset))
            guard let chunk = try read(offset, size), chunk.count == size else { throw Failure.truncated }
            let box = try AES.GCM.seal(chunk, using: key, authenticating: additionalData(url, length, offset))
            guard let data = box.combined else { throw Failure.invalid }
            try output.write(contentsOf: data)
            offset += Int64(size)
        }
        try output.synchronize()
        try output.close()
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.moveItem(at: tmp, to: url)
        for i in row.versions.indices {
            row.versions[i].setBytes(length, resource: resource)
        }
        do { try persist(row) } catch { try? fm.removeItem(at: url); throw error }
    }

    func exportMedia(_ id: AvaMessageKey, resource: String, to destination: URL) throws {
        guard let length = rows[id]?.resources[resource], length > 0, length <= Self.maxFileSize else { throw Failure.missing }
        try makeProtectedDirectory(destination.deletingLastPathComponent())
        let tmp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".partial")
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure.invalid }
        defer { if fm.fileExists(atPath: tmp.path) { try? fm.removeItem(at: tmp) } }
        let output = try FileHandle(forWritingTo: tmp)
        defer { try? output.close() }
        try readMedia(id, resource: resource, length: length) { chunk in try output.write(contentsOf: chunk) }
        try output.close()
        try fm.moveItem(at: tmp, to: destination)
    }

    /// Inline thumbnails stay in memory and never enter Telegram's shared media cache.
    func imageData(_ id: AvaMessageKey, resource: String, maximum: Int64) throws -> Data {
        guard let length = rows[id]?.resources[resource], length > 0, length <= maximum else { throw Failure.missing }
        var result = Data(capacity: Int(length))
        try readMedia(id, resource: resource, length: length) { result.append($0) }
        return result
    }

    private func readMedia(_ id: AvaMessageKey, resource: String, length: Int64, consume: (Data) throws -> Void) throws {
        let url = blobURL(id, resource: resource)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var offset: Int64 = 0
        while offset < length {
            let size = min(chunkSize, Int(length - offset))
            // The combined representation uses the standard 12-byte nonce and 16-byte tag.
            guard let data = try input.read(upToCount: size + 28), data.count == size + 28 else { throw Failure.truncated }
            let chunk = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: additionalData(url, length, offset))
            try consume(chunk)
            offset += Int64(chunk.count)
        }
        if let extra = try input.read(upToCount: 1), !extra.isEmpty { throw Failure.invalid }
    }

    func list(peer: Int64? = nil) -> [AvaRecord] {
        rows.values.filter { peer == nil || $0.key.peer == peer }.sorted {
            if $0.statusDate == $1.statusDate { return $0.sentAt > $1.sentAt }
            return $0.statusDate > $1.statusDate
        }
    }

    func mediaInventory(peer: Int64?) -> AvaStorageSnapshot {
        AvaStorageSnapshot(owner: inventoryOwner, peer: peer, rows: rows.values)
    }

    /// Commit each updated encrypted record before removing its orphan files.
    /// An interrupted cleanup can leave an orphan for the next sweep, never a
    /// row that claims to own a file we have already wiped.
    @discardableResult
    func removeMedia(_ snapshot: AvaStorageSnapshot, kinds: Set<AvaMediaKind>,
                     didCommit: (AvaMessageKey, Set<String>) -> Void = { _, _ in }) throws -> AvaStorageAmount {
        guard snapshot.owner == inventoryOwner else { throw Failure.invalid }
        var removed = AvaStorageAmount()
        guard !kinds.isEmpty else { return removed }
        var incomplete = false
        for (key, files) in snapshot.candidates {
            guard snapshot.peer == nil || snapshot.peer == key.peer, var row = rows[key], !row.viewOnce else { continue }
            let current = AvaStorageSnapshot(owner: inventoryOwner, peer: key.peer, rows: [row])
            let matches = files.filter { resource, file in
                kinds.contains(file.kind) && current.candidates[key]?[resource] == file
            }
            guard !matches.isEmpty else { continue }
            let resources = Set(matches.keys)
            row.clearedResources = (row.clearedResources ?? []).union(resources)
            for i in row.versions.indices {
                for j in row.versions[i].attachments.indices where resources.contains(row.versions[i].attachments[j].resource) {
                    row.versions[i].attachments[j].bytes = nil
                    row.versions[i].attachments[j].tinyPreview = nil
                    row.versions[i].attachments[j].waveform = nil
                    row.versions[i].attachments[j].roundLayout = nil
                }
            }
            try persist(row)
            didCommit(key, resources)
            for (resource, file) in matches {
                if fm.fileExists(atPath: blobURL(key, resource: resource).path) { incomplete = true }
                else { removed.add(file.size) }
            }
        }
        if incomplete { throw Failure.invalid }
        return removed
    }

    func erase(_ id: AvaMessageKey) throws {
        guard let row = rows[id] else { return }
        try fm.removeItem(at: recordURL(id))
        if row.keptPhoto {
            keptCount -= 1
            keptBytes -= row.resources.values.reduce(0, +)
        }
        rows[id] = nil
        deletedKeys[id.peer]?.remove(id)
        if deletedKeys[id.peer]?.isEmpty == true { deletedKeys[id.peer] = nil }
        // The metadata has already been removed. Account for all blobs even if
        // one was separately evicted. Orphans are also collected on the next open.
        var failure: Error?
        for (resource, bytes) in row.resources {
            attachmentsSize -= bytes
            let url = blobURL(id, resource: resource)
            do { try fm.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    func trim(options: AvaArchiveOptions, now: Date = Date()) throws {
        let maxBytes = Int64(max(1, options.megabytes)) * 1024 * 1024
        let cutoff = options.days > 0 ? now.addingTimeInterval(-Double(options.days) * 86_400) : Date.distantPast
        // A busy channel must not crowd out the edits and deletions the archive
        // was built to keep. A media quota alone must never evict plain text.
        for row in rows.values.filter({ !$0.keptPhoto && $0.statusDate < cutoff }) { try erase(row.key) }
        guard rollingCount > Self.limitCount || rollingBytes > maxBytes else { return }
        let candidates = rows.values.filter { !$0.keptPhoto }.sorted { left, right in
            let keepLeft = left.isEdited || left.removedAt != nil || left.viewOnce
            let keepRight = right.isEdited || right.removedAt != nil || right.viewOnce
            if keepLeft != keepRight { return !keepLeft }
            return (left.statusDate, left.sentAt, left.key.number) < (right.statusDate, right.sentAt, right.key.number)
        }
        let targetCount = rollingCount > Self.limitCount ? Self.limitCount - 128 : Self.limitCount
        for row in candidates {
            if rollingCount <= targetCount && rollingBytes <= maxBytes { break }
            if rollingCount > targetCount || !row.resources.isEmpty { try erase(row.key) }
        }
    }
}

/// A read-only view over the active chat page. Compare the original index, including
/// the message number, so multiple items sent in the same second stay in order.
public enum AvaTimeline {
    /// Compare successive pages only. A hole fill, location change or an initial
    /// load must never wait for the account's history observer.
    public struct VisiblePage {
        private var previous: Set<Int32>?
        public init() {}
        public mutating func update(_ ids: Set<Int32>?, sameLocation: Bool) -> Bool {
            defer { previous = ids }
            guard sameLocation, let previous, let ids else { return false }
            return !previous.isSubset(of: ids)
        }
    }

    public struct Position: Comparable, Sendable {
        public let time: Int32
        public let number: Int32
        public init(_ time: Int32, _ number: Int32) {
            self.time = time
            self.number = number
        }
        public static func < (lhs: Position, rhs: Position) -> Bool {
            (lhs.time, lhs.number) < (rhs.time, rhs.number)
        }
    }

    /// The vault supplies ascending records for a single peer. A nil bound means that
    /// Telegram has reached that end of the history, including a completely empty chat.
    public static func page(_ records: [AvaRecord], peer: Int64, namespace: Int32, live: Set<Int32>,
                            lower: Position?, upper: Position?, thread: Int64? = nil,
                            separateTopics: Bool = false, includeOpened: Bool = false) -> [AvaRecord] {
        var result: [AvaRecord] = []
        for record in records {
            let key = record.key
            guard key.peer == peer, key.namespace == namespace, key.number > 0,
                  record.removedAt != nil, (!record.viewOnce || includeOpened), !record.versions.isEmpty,
                  !live.contains(key.number) else { continue }
            if let thread {
                // In a reply view its root is supplied by Telegram, not by the reply list.
                guard record.thread == thread, Int64(key.number) != thread else { continue }
            } else if separateTopics, record.thread != nil {
                continue
            }
            let point = Position(record.sentAt, key.number)
            if let lower, point < lower { continue }
            if let upper, point > upper { continue }
            result.append(record.viewOnce && !record.latest.attachments.isEmpty ? record.concealedCopy : record)
        }
        return result
    }
}
