import Foundation

/// The reply header and all offsets use Telegram's UTF-16 coordinates.
/// Only the excerpt can shrink. The outgoing message stays byte-for-byte intact.
struct AvaReplyText: Equatable {
    let text: String
    let headerLength: Int
    let authorLength: Int
    let bodyOffset: Int
    let originalBody: Range<Int>?
    let answerOffset: Int

    init?(_ row: AvaRecord, answer: String, limit: Int, rules: AvaLiveRules = .current) {
        guard row.removedAt != nil, !row.versions.isEmpty, !row.viewOnce, row.chatKind != .secret,
              limit > 0, answer.utf16.count < limit else { return nil }
        let separator = answer.isEmpty ? "" : "\n"
        let available = limit - answer.utf16.count - separator.utf16.count
        let author = row.sender.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rules[.quoteAuthorStyle] == 0 ? "" : String(author.prefix(rules[.quoteAuthorCharacters]))
        let prefix = name.isEmpty ? "" : name + [": ", " · ", " — "][rules[.quoteDivider]]
        let raw = row.latest.text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if !trimmed.isEmpty {
            body = trimmed
        } else if let file = row.latest.attachments.first {
            let label: String
            switch file.kind {
            case "Фото": label = "📷 Фото"
            case "Видео": label = "📹 Видео"
            case "Кружок": label = "📹 Кружок"
            case "Голосовое": label = "🎤 Голосовое"
            case "Стикер": label = (file.stickerEmoji ?? "🏷") + " Стикер"
            case "Аудио": label = "🎵 Аудио"
            default: label = "📎 " + (file.kind.isEmpty ? "Файл" : file.kind)
            }
            body = rules[.quoteMediaIcons] == 1 ? label : String(label.drop(while: { !$0.isWhitespace }).dropFirst())
        } else {
            body = "Сообщение"
        }
        let space = available - prefix.utf16.count
        guard space > 0 else { return nil }
        let excerpt = body.prefix(rules[.quoteCharacters])
        let clipped = excerpt.endIndex != body.endIndex || excerpt.utf16.count > space
        var retained = ""
        var remaining = space - (clipped ? 1 : 0)
        for character in excerpt {
            let size = character.utf16.count
            if size > remaining { break }
            retained.append(character)
            remaining -= size
        }
        guard !retained.isEmpty else { return nil }
        let header = prefix + retained + (clipped ? "…" : "")
        self.text = header + separator + answer
        self.headerLength = header.utf16.count
        self.authorLength = name.utf16.count
        self.bodyOffset = prefix.utf16.count
        self.answerOffset = header.utf16.count + separator.utf16.count
        if trimmed.isEmpty {
            self.originalBody = nil
        } else {
            let offset = (raw as NSString).range(of: trimmed, options: .literal).location
            self.originalBody = offset ..< (offset + retained.utf16.count)
        }
    }
}

/// A match points at the exact revision containing the text or filename.
public struct AvaArchiveHit: Sendable {
    public let record: AvaRecord
    public let revision: Int
    public let excerpt: String?
    public let file: String?

    public static func find(in record: AvaRecord, term: String) -> AvaArchiveHit? {
        let latest = record.versions.count - 1
        guard latest >= 0 else { return nil }
        if term.isEmpty {
            return AvaArchiveHit(record: record, revision: latest, excerpt: nil, file: nil)
        }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        for index in record.versions.indices.reversed() {
            let item = record.versions[index]
            if let match = item.text.range(of: term, options: options) {
                let text = item.text
                // Include a close sentence boundary instead of hiding one or
                // two letters of the first word behind an ellipsis.
                let rules = AvaLiveRules.current
                var start = text.index(match.lowerBound, offsetBy: -rules[.archiveBefore], limitedBy: text.startIndex) ?? text.startIndex
                var end = text.index(match.upperBound, offsetBy: rules[.archiveAfter], limitedBy: text.endIndex) ?? text.endIndex
                for _ in 0 ..< 12 where start > text.startIndex {
                    let previous = text.index(before: start)
                    if text[previous].isWhitespace { break }
                    start = previous
                }
                for _ in 0 ..< 12 where end < text.endIndex {
                    if text[end].isWhitespace { break }
                    end = text.index(after: end)
                }
                let excerpt = (start == text.startIndex ? "" : "…") +
                    text[start ..< end].split(whereSeparator: \.isWhitespace).joined(separator: " ") +
                    (end == text.endIndex ? "" : "…")
                return AvaArchiveHit(record: record, revision: index, excerpt: excerpt, file: nil)
            }
            if let file = item.attachments.first(where: { $0.name.range(of: term, options: options) != nil }) {
                return AvaArchiveHit(record: record, revision: index, excerpt: nil, file: file.name)
            }
        }
        if record.chat.range(of: term, options: options) != nil || record.sender.range(of: term, options: options) != nil {
            return AvaArchiveHit(record: record, revision: latest, excerpt: nil, file: nil)
        }
        return nil
    }
}

/// Logical file sizes, excluding metadata and encryption overhead. Count a
/// resource once per message, including when it appears in several revisions.
public struct AvaStorageAmount: Equatable, Sendable {
    public private(set) var count = 0
    public private(set) var bytes: Int64 = 0

    public init() {}

    mutating func add(_ size: Int64) {
        count += 1
        bytes += size
    }

    mutating func add(_ other: AvaStorageAmount) {
        count += other.count
        bytes += other.bytes
    }
}

/// A scoped snapshot also limits a cleanup to files present when the user
/// saw the confirmation. New arrivals can never be swept up by a stale tap.
public struct AvaStorageSnapshot: Sendable {
    struct File: Equatable, Sendable {
        let kind: AvaMediaKind
        let size: Int64
    }

    let owner: UUID
    let peer: Int64?
    private(set) var candidates: [AvaMessageKey: [String: File]] = [:]
    public private(set) var byKind: [AvaMediaKind: AvaStorageAmount] = [:]
    public private(set) var preserved = AvaStorageAmount()
    public private(set) var total = AvaStorageAmount()
    public private(set) var messages = 0
    public private(set) var revisions = 0

    init(owner: UUID, peer: Int64?, rows: some Sequence<AvaRecord>) {
        self.owner = owner
        self.peer = peer
        for row in rows where peer == nil || row.key.peer == peer {
            messages += 1
            revisions += max(0, row.versions.count - 1)
            var seen = Set<String>()
            // Inline emoji belong to the message text, including when one of
            // the older revisions is the only remaining user of that document.
            for version in row.versions {
                for file in version.emojiFiles ?? [] {
                    if let size = file.bytes, seen.insert(file.resource).inserted {
                        preserved.add(size)
                        total.add(size)
                    }
                }
            }
            for version in row.versions.reversed() {
                for file in version.attachments {
                    guard let size = file.bytes, seen.insert(file.resource).inserted else { continue }
                    total.add(size)
                    guard !row.viewOnce, file.emojiFileId == nil else {
                        preserved.add(size)
                        continue
                    }
                    let kind = AvaMediaKind(label: file.kind)
                    candidates[row.key, default: [:]][file.resource] = File(kind: kind, size: size)
                    byKind[kind, default: AvaStorageAmount()].add(size)
                }
            }
        }
    }

    public func amount(for kinds: Set<AvaMediaKind>) -> AvaStorageAmount {
        kinds.reduce(into: AvaStorageAmount()) { sum, kind in
            if let amount = byKind[kind] { sum.add(amount) }
        }
    }
}
