import Foundation
import Postbox
import SwiftSignalKit

extension AvaRoundVideoLayout {
    // Keep only Telegram's display events in the authenticated vault. No
    // cloud file reference, thumbnail, peer or access hash is necessary.
    init?(seconds: Double, metadata: TelegramMediaVideoDisplayMetadata) {
        guard seconds.isFinite, seconds > 0, seconds <= 604800, (1 ... 1024).contains(metadata.events.count) else { return nil }
        let encoder = PostboxEncoder()
        metadata.encode(encoder)
        let bytes = encoder.makeData()
        guard !bytes.isEmpty, bytes.count <= 512 * 1024 else { return nil }
        self.init(seconds: seconds, timeline: bytes)
    }

    var displayMetadata: TelegramMediaVideoDisplayMetadata? {
        guard seconds.isFinite, seconds > 0, seconds <= 604800, !timeline.isEmpty, timeline.count <= 512 * 1024 else { return nil }
        let value = TelegramMediaVideoDisplayMetadata(decoder: PostboxDecoder(buffer: MemoryBuffer(data: timeline)))
        return (1 ... 1024).contains(value.events.count) ? value : nil
    }
}

/// Telegram's own photo, video, audio and document nodes read exactly the same data
/// interface as other local files. The archive owns any short-lived, protected export.
/// No Cloud resource identifiers, mutable references or remote file URLs are restored.
private final class AvaInlineResource: LocalFileMediaResource, ScopedLocalMediaResource {
    private weak var archive: AvaArchive?
    private var messageKey: AvaMessageKey?
    private var attachment: AvaAttachment?
    private let guardLock = NSLock()
    private var current: URL?
    private var loading = false
    private var listeners: [UUID: (URL?) -> Void] = [:]

    init(archive: AvaArchive, key: AvaMessageKey, item: AvaAttachment, id: Int64) {
        self.archive = archive
        self.messageKey = key
        self.attachment = item
        super.init(fileId: id, size: item.bytes)
    }

    required init(decoder: PostboxDecoder) { super.init(decoder: decoder) }
    required init(from decoder: Decoder) throws { try super.init(from: decoder) }

    deinit {
        for callback in listeners.values { callback(nil) }
        if let current { try? FileManager.default.removeItem(at: current.deletingLastPathComponent()) }
    }

    func localContent() -> Signal<MediaResourceData, NoError> {
        return Signal { [self] subscriber in
            // Telegram's FFmpeg reader waits for a final value. A locked phone, a
            // removed record or a failed integrity check must terminate reads at EOF.
            let length = self.attachment?.bytes ?? 0
            let emit: (URL?) -> Void = { url in
                let value = MediaResourceData(path: url?.path ?? "/dev/null", offset: 0, size: url == nil ? 0 : length, complete: true)
                subscriber.putNext(value)
                subscriber.putCompletion()
            }
            guard let archive, let messageKey, let attachment, length > 0 else {
                emit(nil)
                return EmptyDisposable
            }
            let request = UUID()
            guardLock.lock()
            if let current, FileManager.default.fileExists(atPath: current.path) {
                guardLock.unlock()
                emit(current)
                return EmptyDisposable
            }
            listeners[request] = emit
            let begin = !loading
            loading = true
            guardLock.unlock()
            if begin {
                archive.exportForRendering(messageKey, item: attachment) { [weak self] result in
                    let url = try? result.get()
                    guard let self else {
                        if let url { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                        return
                    }
                    self.guardLock.lock()
                    self.loading = false
                    self.current = url
                    let callbacks = Array(self.listeners.values)
                    self.listeners.removeAll()
                    self.guardLock.unlock()
                    for callback in callbacks { callback(url) }
                }
            }
            return ActionDisposable { [weak self] in
                guard let self else { return }
                self.guardLock.lock()
                self.listeners[request] = nil
                self.guardLock.unlock()
            }
        }
    }
}

public extension AvaDeletedMessageAttribute {
    /// Build a projection only. Formatting and native file attributes are restored,
    /// while network-backed actions, buttons, authorship claims and cloud access hashes are omitted.
    func displayContent(includeSender: Bool = false) -> (text: String, attributes: [MessageAttribute], media: [Media], tags: MessageTags, associatedMedia: [MediaId: Media]) {
        var attributes: [MessageAttribute] = [self]
        guard let row = record, let archive else { return ("Удалено", attributes, [], [], [:]) }
        if row.viewOnce {
            let text = row.latest.attachments.isEmpty ? row.latest.text : row.concealedCopy.latest.text
            return ("①  " + text, attributes, [], [], [:])
        }
        let revision = row.latest
        var text = revision.text
        // TextFormat matches custom emoji by the document id. The file itself
        // is backed exclusively by the protected local vault, with no access hash.
        var associatedMedia: [MediaId: Media] = [:]
        for item in revision.emojiFiles ?? [] {
            guard let fileId = item.emojiFileId, let size = item.bytes, size > 0 else { continue }
            let mediaId = MediaId(namespace: Namespaces.Media.CloudFile, id: fileId)
            let resource = AvaInlineResource(archive: archive, key: row.key, item: item, id: item.localId ?? fileId)
            let dimensions = PixelDimensions(width: max(1, item.width ?? 100), height: max(1, item.height ?? 100))
            let mime = item.mimeType ?? "image/webp"
            let name = mime == "video/webm" ? "emoji.webm" : mime == "application/x-tgsticker" ? "emoji.tgs" : "emoji.webp"
            var fields: [TelegramMediaFileAttribute] = [
                .FileName(fileName: name), .ImageSize(size: dimensions),
                .CustomEmoji(isPremium: item.emojiPremium ?? true, isSingleColor: item.emojiSingleColor ?? false,
                             alt: item.stickerEmoji ?? "✨", packReference: nil)
            ]
            if mime == "video/webm" {
                fields.append(.Video(duration: 1, size: dimensions, flags: [], preloadSize: nil, coverTime: nil, videoCodec: nil))
            }
            associatedMedia[mediaId] = TelegramMediaFile(fileId: mediaId, partialReference: nil, resource: resource,
                previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: item.tinyPreview, mimeType: mime,
                size: size, attributes: fields, alternativeRepresentations: [])
        }
        if let encoded = revision.entities, let entities = try? JSONDecoder().decode([MessageTextEntity].self, from: encoded) {
            let count = text.utf16.count
            var safe: [MessageTextEntity] = []
            for entity in entities {
                guard !entity.range.isEmpty, entity.range.lowerBound >= 0, entity.range.upperBound <= count,
                      let range = Range(NSRange(location: entity.range.lowerBound, length: entity.range.count), in: text) else { continue }
                switch entity.type {
                case .Bold, .Italic, .Code, .Pre, .Underline, .Strikethrough, .BlockQuote, .Spoiler:
                    safe.append(entity)
                case let .CustomEmoji(_, fileId):
                    if associatedMedia[MediaId(namespace: Namespaces.Media.CloudFile, id: fileId)] != nil {
                        safe.append(MessageTextEntity(range: entity.range, type: .CustomEmoji(stickerPack: nil, fileId: fileId)))
                    } else if text[range] == "\u{fffc}" {
                        // Only the object placeholder has no Unicode fallback.
                        // Keep the UTF-16 length stable for the following ranges.
                        text.replaceSubrange(range, with: "⭐")
                    }
                default: break
                }
            }
            if !safe.isEmpty { attributes.append(TextEntitiesMessageAttribute(entities: safe)) }
        }
        // If that participant isn't on this page, preserve the saved display
        // name without forging a Telegram peer or shifting any entity ranges.
        if includeSender && !row.sender.isEmpty && row.sender != "Собеседник" {
            text += (text.isEmpty ? "" : "\n") + "— " + row.sender
        }
        var media: [Media] = []
        var tags: MessageTags = []
        for item in revision.attachments {
            guard let bytes = item.bytes else {
                let name = item.kind == "Файл" ? item.name : item.kind
                text += (text.isEmpty ? "" : "\n") + name + " · файл не сохранён"
                continue
            }
            let id = item.localId ?? Int64(item.resource.hashValue)
            let resource = AvaInlineResource(archive: archive, key: row.key, item: item, id: id)
            let dimensions = PixelDimensions(width: max(1, item.width ?? 640), height: max(1, item.height ?? 480))
            if item.kind == "Фото" {
                let representation = TelegramMediaImageRepresentation(dimensions: dimensions, resource: resource, progressiveSizes: [], immediateThumbnailData: nil)
                let photo = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.LocalImage, id: id),
                                               representations: [representation], immediateThumbnailData: item.tinyPreview,
                                               reference: nil, partialReference: nil, flags: [])
                media.append(photo)
            } else {
                var fields: [TelegramMediaFileAttribute] = [.FileName(fileName: item.name)]
                let duration = max(0, item.duration ?? 0)
                switch item.kind {
                case "Голосовое", "Аудио":
                    let voice = item.kind == "Голосовое"
                    fields.append(.Audio(isVoice: voice, duration: duration, title: item.title, performer: item.artist, waveform: item.waveform))
                    if voice { tags.insert(.voiceOrInstantVideo) } else { tags.insert(.music) }
                case "Кружок", "Видео", "GIF":
                    let round = item.kind == "Кружок"
                    if item.kind == "GIF" { fields.append(.Animated) }
                    if round { tags.insert(.voiceOrInstantVideo) }
                    let layout = round ? item.roundLayout : nil
                    let metadata = layout?.displayMetadata
                    let seconds = metadata == nil ? Double(duration) : (layout?.seconds ?? Double(duration))
                    fields.append(.Video(duration: seconds, size: dimensions, flags: round ? [.instantRoundVideo] : [],
                                         preloadSize: nil, coverTime: nil, videoCodec: nil, displayMetadata: metadata))
                case "Стикер":
                    fields.append(.Sticker(displayText: item.stickerEmoji ?? "", packReference: nil, maskData: nil))
                    fields.append(.ImageSize(size: dimensions))
                    if item.mimeType == "video/webm" {
                        fields.append(.Video(duration: Double(duration), size: dimensions, flags: [], preloadSize: nil, coverTime: nil, videoCodec: nil))
                    }
                default: break
                }
                let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: id), partialReference: nil,
                                             resource: resource, previewRepresentations: [], videoThumbnails: [],
                                             immediateThumbnailData: item.tinyPreview, mimeType: item.mimeType ?? "application/octet-stream",
                                             size: bytes, attributes: fields, alternativeRepresentations: [])
                media.append(file)
            }
        }
        return (text, attributes, media, tags, associatedMedia)
    }
}
