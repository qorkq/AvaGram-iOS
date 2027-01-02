import Foundation

public extension AvaRecord {
    /// Reserve room for the existing draft and a separator. Truncate only the
    /// quote, on a complete grapheme, never through an emoji or a flag.
    func replyExcerpt(draftLength: Int, limit: Int = 4096) -> String? {
        guard !viewOnce, chatKind != .secret, removedAt != nil, !versions.isEmpty,
              draftLength >= 0, limit > 2, draftLength < limit - 2 else { return nil }
        let maximum = min(1024, limit - draftLength - 2)
        let text = latest.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = text.isEmpty ? latest.attachments.map(\.kind).joined(separator: ", ") : text
        guard !body.isEmpty else { return nil }
        let author = sender.split(whereSeparator: \.isNewline).joined(separator: " ")
        let quote = author.isEmpty ? body : author + " · " + body
        if quote.utf16.count <= maximum { return quote }
        let prefix = (quote as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: maximum - 1))
        var count = NSMaxRange(prefix)
        if count >= maximum { count = (quote as NSString).rangeOfComposedCharacterSequence(at: count - 1).location }
        guard count > (author.isEmpty ? 0 : author.utf16.count + 3) else { return nil }
        return (quote as NSString).substring(to: count) + "…"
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
                var start = text.index(match.lowerBound, offsetBy: -32, limitedBy: text.startIndex) ?? text.startIndex
                var end = text.index(match.upperBound, offsetBy: 66, limitedBy: text.endIndex) ?? text.endIndex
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
