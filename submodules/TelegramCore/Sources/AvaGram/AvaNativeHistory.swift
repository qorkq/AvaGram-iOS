import Foundation
import Postbox
import SwiftSignalKit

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
    func displayContent(includeSender: Bool = false) -> (text: String, attributes: [MessageAttribute], media: [Media], tags: MessageTags) {
        var attributes: [MessageAttribute] = [self]
        guard let row = record, let archive else { return ("Удалено", attributes, [], []) }
        if row.viewOnce {
            let text = row.latest.attachments.isEmpty ? row.latest.text : row.concealedCopy.latest.text
            return ("①  " + text, attributes, [], [])
        }
        let revision = row.latest
        var text = revision.text
        if let encoded = revision.entities, let entities = try? JSONDecoder().decode([MessageTextEntity].self, from: encoded) {
            let count = text.utf16.count
            let safe = entities.filter { entity in
                guard entity.range.lowerBound >= 0, entity.range.upperBound <= count else { return false }
                switch entity.type {
                case .Bold, .Italic, .Code, .Pre, .Underline, .Strikethrough, .BlockQuote, .Spoiler: return true
                default: return false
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
                    fields.append(.Video(duration: Double(duration), size: dimensions, flags: round ? [.instantRoundVideo] : [],
                                         preloadSize: nil, coverTime: nil, videoCodec: nil))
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
        return (text, attributes, media, tags)
    }
}
