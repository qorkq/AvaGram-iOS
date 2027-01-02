// Compiled into a disposable SIMULATOR TelegramCore only by prepare-chat.py.
// No Telegram account, network credentials, production account directory or device build is involved.
#if !targetEnvironment(simulator)
#error("SimulatorChat must never be in a device target")
#endif
import Foundation
import Postbox
import SwiftSignalKit

public enum AvaSimulatorChat {
    private static let me = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(500000101))
    public static let partner = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(500000102))
    public static let photoPeer = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(500000103))
    private static let removedNumbers: [Int32] = [2, 4, 5, 6]
    private static let emojiId: Int64 = 700000042
    private static let caption = "Этот снимок покажут на выставке 🌟 🌟"
    private static let starRanges: [Range<Int>] = {
        let end = caption.utf16.count
        return [(end - 5) ..< (end - 3), (end - 2) ..< end]
    }()

    public static func mark(_ phase: String) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try? Data(phase.utf8).write(to: documents.appendingPathComponent("qa-" + phase), options: .atomic)
        print("AvaGram test reached " + phase)
    }

    /// Do not let a slow simctl process photograph the next screen. The
    /// recorder acknowledges every screenshot in this temporary container.
    public static func waitForCapture(_ name: String, attempts: Int = 1800, perform: @escaping () -> Void) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if FileManager.default.fileExists(atPath: documents.appendingPathComponent("captured-" + name).path) {
            perform()
        } else if attempts == 0 {
            mark("capture-timeout-" + name)
            perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForCapture(name, attempts: attempts - 1, perform: perform) }
        }
    }

    /// Exercise the production transform without submitting a message to Telegram.
    public static func verifyReply(_ subject: EngineMessageReplySubject, account: Account) {
        let _ = account.postbox.transaction { transaction -> Void in
            let answer = "Увидимся 👋"
            let rich = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 8, type: .Bold)])
            let outgoing = EnqueueMessage.message(text: answer, attributes: [rich], inlineStickers: [:],
                mediaReference: nil, threadId: nil, replyToMessageId: subject, replyToStoryId: nil,
                localGroupingKey: nil, correlationId: 42, bubbleUpEmojiOrStickersets: [])
            guard let source = subject.avaSource,
                  let expected = AvaReplyText(source.record, answer: answer, limit: 4096, rules: source.rules),
                  let result = avaResolveArchivedReplies([(true, outgoing), (true, outgoing)],
                    account: account, peerId: partner, transaction: transaction), result.count == 2,
                  case let .message(text, attributes, _, media, _, reply, _, _, correlation, _) = result[0].1,
                  text == expected.text, media == nil, reply == nil, correlation == 42,
                  !attributes.contains(where: { $0 is ReplyMessageAttribute }),
                  let formatted = attributes.compactMap({ $0 as? TextEntitiesMessageAttribute }).first,
                  formatted.entities.contains(where: {
                      if case .BlockQuote = $0.type { return $0.range == 0 ..< expected.headerLength }
                      return false
                  }),
                  formatted.entities.contains(where: {
                      if case .Bold = $0.type { return $0.range == expected.answerOffset ..< (expected.answerOffset + 8) }
                      return false
                  }),
                  case let .message(second, _, _, _, _, nextReply, _, _, _, _) = result[1].1,
                  second == answer, nextReply == nil,
                  avaResolveArchivedReplies([(true, outgoing)], account: account, peerId: photoPeer, transaction: transaction) == nil
            else { mark("timeout-quote-payload"); return }
            mark("quote-payload")
        }.start()
    }

    private static func user(_ id: PeerId, _ first: String, _ last: String) -> TelegramUser {
        return TelegramUser(id: id, accessHash: nil, firstName: first, lastName: last, username: nil, phone: nil, photo: [],
                            botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil,
                            nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                            subscriberCount: nil, verificationIconFileId: nil)
    }

    /// The official ComposerHarness uses an isolated Postbox and an unreachable loopback
    /// proxy. Seed an empty test directory before the app opens its first account.
    public static func bootstrap(manager: AccountManager<TelegramAccountManagerTypes>, root: String,
                                 encryption: ValueBoxEncryptionParameters) -> Signal<Void, NoError> {
        precondition(CommandLine.arguments.contains("--ui-test") && root.hasSuffix("/telegram-ui-tests-data/telegram-data"))
        mark("bootstrap")
        let create = manager.transaction { transaction -> AccountRecordId in
            precondition(transaction.getRecords().isEmpty && transaction.getCurrentAuth() == nil)
            let _ = updateProxySettingsInteractively(transaction: transaction) { _ in
                let local = ProxyServerSettings(host: "127.0.0.1", port: 1, connection: .socks5(username: nil, password: nil))
                return ProxySettings(enabled: true, servers: [local], activeServer: local, useForCalls: false)
            }
            let id = transaction.createRecord([])
            transaction.setCurrentId(id)
            return id
        }
        return create |> mapToSignal { id -> Signal<Void, NoError> in
            let path = root + "/" + accountRecordIdPathName(id) + "/postbox"
            let open = openPostbox(basePath: path, seedConfiguration: telegramPostboxSeedConfiguration, encryptionParameters: encryption,
                                   timestampForAbsoluteTimeBasedOperations: Int32(Date().timeIntervalSince1970),
                                   isMainProcess: false, isTemporary: false, isReadOnly: false, useCopy: false, useCaches: false,
                                   removeDatabaseOnError: false)
            return open |> mapToSignal { result -> Signal<Void, NoError> in
                switch result {
                case .upgrading: return .complete()
                case .error: mark("open-error"); return .never()
                case let .postbox(store):
                    return store.transaction { tx -> Void in
                        tx.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                                                           peerId: me, state: nil, invalidatedChannels: []))
                        tx.updatePeersInternal([user(me, "Алексей", "Орлов"), user(partner, "Маша", "Соколова")]) { _, peer in peer }
                        // An offline user without this cached response remains in
                        // BusinessIntro.unknown. Telegram intentionally holds the entire
                        // initial history until it knows whether a greeting is needed.
                        tx.updatePeerCachedData(peerIds: [me, partner], update: { _, _ in
                            CachedUserData().withUpdatedBusinessIntro(nil).withUpdatedVoiceCallsAvailable(false)
                                .withUpdatedVideoCallsAvailable(false).withUpdatedCallsPrivate(true)
                        })
                        // Give the root chat list a complete local result, even if the simulator is offline.
                        let first = StoreMessage(id: messageId(1), customStableId: nil, globallyUniqueId: nil, groupingKey: nil,
                                                 threadId: nil, timestamp: Int32(Date().timeIntervalSince1970) - 385,
                                                 flags: [], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                                                 authorId: me, text: "В субботу идём в планетарий?", attributes: [], media: [])
                        let _ = tx.addMessages([first], location: .Random)
                        tx.updatePeerChatListInclusion(partner, inclusion: .ifHasMessagesOrOneOf(groupId: .root, pinningIndex: nil, minTimestamp: nil))
                        for group in [PeerGroupId.root, PeerGroupId.group(1)] {
                            let _ = tx.getTopChatListIndices(groupId: group, count: 10)
                            for hole in tx.allChatListHoles(groupId: group) {
                                tx.replaceChatListHole(groupId: group, index: hole.index, hole: nil)
                            }
                        }
                        mark("seeded")
                    }
                }
            } |> take(1)
        } |> deliverOnMainQueue
    }

    private static func messageId(_ number: Int32) -> MessageId {
        return MessageId(peerId: partner, namespace: Namespaces.Message.Cloud, id: number)
    }

    // The test movie contains two moving colour grids in separate rectangles.
    // It has no microphone or camera content. Its video clock is 600 ticks/s.
    private static let roundTimeline: TelegramMediaVideoDisplayMetadata = {
        typealias Layout = TelegramMediaVideoDisplayMetadata
        let main = Layout.Rect(x: 480, y: 480, w: 4800, h: 4800)
        let secondary = Layout.Rect(x: 5987, y: 227, w: 2267, h: 2267)
        return Layout(events: [
            .init(pts: 0, isInstant: true, data: .trackMap(primary: main, secondary: secondary)),
            .init(pts: 0, isInstant: true, data: .layout(swapped: false, pip: true)),
            .init(pts: 0, isInstant: true, data: .shape(.heart)),
            .init(pts: 0, isInstant: true, data: .pipCorner(left: false, bottom: false)),
            .init(pts: 1200, isInstant: false, data: .shape(.hexagon)),
            .init(pts: 1800, isInstant: false, data: .pipCorner(left: true, bottom: true)),
            .init(pts: 2400, isInstant: false, data: .shape(.squircle)),
            .init(pts: 3300, isInstant: false, data: .layout(swapped: true, pip: true)),
            .init(pts: 3750, isInstant: false, data: .shape(.circle))
        ])
    }()

    public static func deleteRound(account: Account, archive: AvaArchive, attempts: Int = 75) {
        let id = messageId(5)
        archive.record(for: id) { row in
            guard let item = row?.latest.attachments.first, item.isStored, item.roundLayout?.displayMetadata == roundTimeline else {
                if attempts == 0 { mark("timeout-round-file"); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    deleteRound(account: account, archive: archive, attempts: attempts - 1)
                }
                return
            }
            let _ = (account.postbox.transaction { tx -> Void in
                tx.deleteMessages([id], forEachMedia: nil)
                precondition(!tx.messageExists(id: id))
            } |> deliverOnMainQueue).start(next: { _ in
                mark("round-deleted")
            })
        }
    }

    public static func isProjectedRound(_ message: Message) -> Bool {
        guard message.avaDeleted?.record?.key.number == 5,
              let file = message.media.first as? TelegramMediaFile, file.isInstantVideo else { return false }
        for attribute in file.attributes {
            if case let .Video(seconds, size, _, _, _, _, metadata) = attribute {
                return seconds == 8.0 && size.width == 848 && size.height == 848 && metadata == roundTimeline
            }
        }
        return false
    }

    public static func populate(_ account: Account) -> Signal<Void, NoError> {
        precondition(account.peerId == me && account.basePath.contains("/telegram-ui-tests-data/"))
        mark("populate")
        let now = Int32(Date().timeIntervalSince1970)
        let photoData = try! Data(contentsOf: Bundle.main.url(forResource: "Apollo17", withExtension: "jpg")!)
        let voiceData = try! Data(contentsOf: Bundle.main.url(forResource: "Voice", withExtension: "ogg")!)
        let fileData = Data("18.00   Планетарий\n19.30   Прогулка".utf8)
        // A small original star with two eyes, distinct from the ordinary
        // Unicode character. Two text ranges share one local WebP document.
        let starData = Data(base64Encoded: "UklGRsABAABXRUJQVlA4TLQBAAAvY8AYEB8gECBTdpT4IRAgHGhSbJFAgDJWnLDK/AfA9isPcltrj2PnB0NW4Zj9CFPOMHYVDIn7FuXe1I+8RauApy8Q9ZPQuICI/k+AXfPdA9QHIFwuEy9XPqTL1Z3Loadwsbxqjhcrm5Z0sbppYdAuDeIQxkh6GpIbccgqaR5SGmnIJmkZUhtcil2SCBeq6PhEF5wRXAVYGzOQHJUOaGWaW2NpEM2s0Fb7qUGyQnOXs0HKh03+5RANVvXPEKyuGjljVhjylMwy+wiimbENWAhmVtcBM2Zmhcb9l6T7r8ZTOmS2w22SdJsOC/FgrF0zoVE5TNObNE1vkp6wZmHvIbUyW8dCbBmrpNsk6TZJmgknhY6nZKeZXbr/knT/JYl4ZmzyLgRHxfWEOQu7h+TJbI6F6DFWx0xwVZ+5iytdZXMsV6kuHm536OHwhYvI+zTi5zj2vtyYWRuxD9jHzMDat0riuEtz19xYRzzBe6CnrFoAq7BpTh1PEC0DPdsCmFmFbel4gmhmGej4ANixwgcfEBsZcFXA2hXoSCelL5xYV7Lz0hMc1pHMW1wElxEcyfzFEzrM898H")!
        let starResource = LocalFileMediaResource(fileId: 30005, size: Int64(starData.count))
        account.postbox.mediaBox.storeResourceData(starResource.id, data: starData, synchronous: true)
        let starFile = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: emojiId),
            partialReference: nil, resource: starResource, previewRepresentations: [], videoThumbnails: [],
            immediateThumbnailData: nil, mimeType: "image/webp", size: Int64(starData.count), attributes: [
                .FileName(fileName: "star.webp"), .ImageSize(size: PixelDimensions(width: 100, height: 100)),
                .CustomEmoji(isPremium: true, isSingleColor: false, alt: "🌟", packReference: nil)
            ], alternativeRepresentations: [])
        let starText = TextEntitiesMessageAttribute(entities: starRanges.map {
            MessageTextEntity(range: $0, type: .CustomEmoji(stickerPack: nil, fileId: emojiId))
        })
        let photoResource = LocalFileMediaResource(fileId: 30001, size: Int64(photoData.count))
        let voiceResource = LocalFileMediaResource(fileId: 30002, size: Int64(voiceData.count))
        let docResource = LocalFileMediaResource(fileId: 30003, size: Int64(fileData.count))
        for (resource, bytes) in [(photoResource, photoData), (voiceResource, voiceData), (docResource, fileData)] {
            account.postbox.mediaBox.storeResourceData(resource.id, data: bytes, synchronous: true)
        }
        let representation = TelegramMediaImageRepresentation(dimensions: PixelDimensions(width: 500, height: 500),
            resource: photoResource, progressiveSizes: [], immediateThumbnailData: nil)
        let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.LocalImage, id: 401),
            representations: [representation], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
        let peaks = Data((0..<63).map { UInt8(truncatingIfNeeded: ($0 * 137 + 5) ^ ($0 * 11)) })
        let voice = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: 402), partialReference: nil,
            resource: voiceResource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil,
            mimeType: "audio/ogg", size: Int64(voiceData.count), attributes: [
                .Audio(isVoice: true, duration: 12, title: nil, performer: nil, waveform: peaks)
            ], alternativeRepresentations: [])
        let document = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: 403), partialReference: nil,
            resource: docResource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil,
            mimeType: "text/plain", size: Int64(fileData.count), attributes: [.FileName(fileName: "Программа.txt")],
            alternativeRepresentations: [])
        func message(_ number: Int32, _ incoming: Bool, _ text: String, _ media: [Media] = [], tags: MessageTags = []) -> StoreMessage {
            return StoreMessage(id: messageId(number), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
                                timestamp: now - (8 - number) * 55, flags: incoming ? [.Incoming] : [], tags: tags, globalTags: [],
                                localTags: [], forwardInfo: nil, authorId: incoming ? partner : me, text: text, attributes: text == caption ? [starText] : [], media: media)
        }
        var messages: [StoreMessage] = [
            message(2, true, "Да, давай встретимся у входа в шесть."),
            message(3, false, "Договорились!"),
            message(4, true, "", [voice], tags: .voiceOrInstantVideo),
            message(5, true, caption, [image]),
            message(6, false, "", [document]),
            message(7, true, "Билеты уже у меня ❤️")
        ]
        if CommandLine.arguments.contains("--ava-round-qa") {
            let data = try! Data(contentsOf: Bundle.main.url(forResource: "RoundLayout", withExtension: "mp4")!)
            let resource = LocalFileMediaResource(fileId: 30006, size: Int64(data.count))
            account.postbox.mediaBox.storeResourceData(resource.id, data: data, synchronous: true)
            let video = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: 405),
                partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [],
                immediateThumbnailData: nil, mimeType: "video/mp4", size: Int64(data.count), attributes: [
                    .FileName(fileName: "round.mp4"),
                    .Video(duration: 8.0, size: PixelDimensions(width: 848, height: 848), flags: [.instantRoundVideo],
                           preloadSize: nil, coverTime: nil, videoCodec: nil, displayMetadata: roundTimeline)
                ], alternativeRepresentations: [])
            messages = [
                message(4, false, "Как выглядят новые кружки?"),
                message(5, true, "", [video], tags: .voiceOrInstantVideo),
                message(6, true, "Можно менять форму и переключать камеры.")
            ]
        }
        return account.postbox.transaction { tx -> Void in
            tx.storeMediaIfNotPresent(media: starFile)
            let _ = tx.addMessages(messages, location: .Random)
            // This simulator owns every id of this offline peer. Only after both
            // writes can the fixture assert that the entire history is present.
            tx.closeHistoryRange(peerId: partner, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 1 ... (Int32.max - 1))
            tx.resetIncomingReadStates([partner: [Namespaces.Message.Cloud: .idBased(maxIncomingReadId: 7, maxOutgoingReadId: 7,
                                                                                   maxKnownId: 7, count: 0, markedUnread: false)]])
            tx.updatePeerChatListInclusion(partner, inclusion: .ifHasMessagesOrOneOf(groupId: .root, pinningIndex: nil, minTimestamp: nil))
        } |> deliverOnMainQueue
    }

    /// Wait for Telegram to produce real message nodes. A slow simulator must
    /// never delete the fixtures while the history is still loading.
    public static func whenVisible(attempt: Int = 0, ids: @escaping () -> Set<Int32>, run: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 2.5 : 0.4)) {
            let visible = ids()
            if visible.isSuperset(of: [4, 5, 6]) {
                mark("initial-" + String(visible.count))
                run()
            } else if attempt < 50 {
                whenVisible(attempt: attempt + 1, ids: ids, run: run)
            } else {
                mark("timeout-" + String(visible.count))
            }
        }
    }

    public static func deleteAndVerify(account: Account, archive: AvaArchive) {
        let ids = removedNumbers.map(messageId)
        let _ = (account.postbox.transaction { tx -> Void in
            tx.deleteMessages(ids, forEachMedia: nil)
            precondition(ids.allSatisfy { !tx.messageExists(id: $0) } && tx.messageExists(id: messageId(1)))
        } |> deliverOnMainQueue).start(next: { _ in
            mark("deleted")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                archive.list(peer: partner.toInt64()) { result in
                    guard case let .success(items) = result else { mark("vault-error"); return }
                    let gone = items.filter { $0.removedAt != nil }
                    guard gone.map({ $0.key.number }).sorted() == removedNumbers, items.count == 7 else {
                        mark("counts-\(items.count)-\(gone.count)")
                        return
                    }
                    var local = 0
                    for row in gone {
                        let projected = AvaDeletedMessageAttribute(record: row, archive: archive).displayContent()
                        if row.key.number == 5 {
                            let key = MediaId(namespace: Namespaces.Media.CloudFile, id: emojiId)
                            let entities = projected.attributes.compactMap { ($0 as? TextEntitiesMessageAttribute)?.entities }.flatMap { $0 }
                            let custom = entities.filter {
                                if case let .CustomEmoji(_, id) = $0.type { return id == emojiId }
                                return false
                            }
                            guard row.latest.emojiFiles?.count == 1, row.latest.emojiFiles?.first?.isStored == true,
                                  projected.text == caption, projected.media.count == 1,
                                  custom.map(\.range) == starRanges, projected.associatedMedia.count == 1,
                                  let file = projected.associatedMedia[key] as? TelegramMediaFile, file.isCustomEmoji,
                                  file.isStaticEmoji, file.resource is ScopedLocalMediaResource else {
                                mark("emoji-mismatch")
                                return
                            }
                            var template = row
                            template.versions[template.versions.count - 1].emojiFiles?[0].emojiSingleColor = true
                            let tintable = AvaDeletedMessageAttribute(record: template, archive: archive).displayContent()
                            guard let single = tintable.associatedMedia[key] as? TelegramMediaFile,
                                  single.isCustomTemplateEmoji, !file.isCustomTemplateEmoji else {
                                mark("emoji-tint-mismatch")
                                return
                            }
                            var fallback = row
                            fallback.versions[fallback.versions.count - 1].emojiFiles = nil
                            let plain = AvaDeletedMessageAttribute(record: fallback, archive: archive).displayContent()
                            guard plain.text == caption, plain.associatedMedia.isEmpty,
                                  !plain.attributes.contains(where: { $0 is TextEntitiesMessageAttribute }) else {
                                mark("emoji-fallback-mismatch")
                                return
                            }
                            mark("emoji-verified")
                        }
                        for media in projected.media {
                            if media is TelegramMediaFile || media is TelegramMediaImage { local += 1 }
                        }
                    }
                    guard local == 3 else { mark("media-\(local)"); return }
                    mark("verified")
                    verifyOtherChats(account: account, archive: archive)
                }
            }
        })
    }

    /// Use an isolated, offline peer and the same Postbox consumption operation
    /// as the app. No receipt is ever transmitted to a real Telegram account.
    private static func verifyPhotoState(account: Account, archive: AvaArchive, image: TelegramMediaImage, bytes: Data) {
        let peer = photoPeer
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 45)
        let stamp = Int32(Date().timeIntervalSince1970)
        var options = archive.options
        options.lock = false // A throwaway simulator has no passcode or Face ID.
        options.allowViewOnce = true
        options.privacy.manualBurn = true
        archive.setOptions(options)
        let photo = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
            timestamp: stamp, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
            authorId: peer, text: "", attributes: [
                AutoremoveTimeoutMessageAttribute(timeout: 86400, countdownBeginTime: stamp),
                AutoclearTimeoutMessageAttribute(timeout: viewOnceTimeout, countdownBeginTime: nil),
                ConsumableContentMessageAttribute(consumed: false)
            ], media: [image])
        func export(_ phase: String, then: @escaping () -> Void) {
            archive.exportOpened(id) { result in
                guard case let .success(url) = result else { mark("photo-export-failed-" + phase); return }
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                guard let original = try? Data(contentsOf: url), original == bytes else {
                    mark("photo-original-mismatch-" + phase)
                    return
                }
                mark("photo-export-" + phase)
                then()
            }
        }
        let _ = (account.postbox.transaction { tx -> Message? in
            tx.updatePeersInternal([user(peer, "Иван", "Нестеров")]) { _, other in other }
            let _ = tx.addMessages([photo], location: .Random)
            return tx.getMessage(id)
        } |> deliverOnMainQueue).start(next: { message in
            guard let message, archive.shouldHoldPhoto(message, cache: nil) else { mark("photo-ineligible"); return }
            archive.savePhoto(message, cache: nil) { saved in
                guard saved else { mark("photo-unsaved"); return }
                archive.captureOpened(message, cache: nil)
                archive.captureOpened(message, cache: nil)
                export("before") {
                    let _ = (account.postbox.transaction { tx -> Bool in
                        guard let actual = tx.getMessage(id) else { return false }
                        return actual.autoclearAttribute?.countdownBeginTime == nil &&
                            actual.attributes.contains(where: { ($0 as? ConsumableContentMessageAttribute)?.consumed == false })
                    } |> deliverOnMainQueue).start(next: { intact in
                        guard intact else { mark("photo-reported-early"); return }
                        archive.burnPhoto(message, cache: nil) { success in
                            guard success else { mark("photo-report-failed"); return }
                            let _ = (account.postbox.transaction { tx -> Bool in
                                guard let actual = tx.getMessage(id) else { return false }
                                let consumed = actual.attributes.contains(where: { ($0 as? ConsumableContentMessageAttribute)?.consumed == true })
                                // Once the timer fires, ManagedAutoremoveMessageOperations replaces
                                // the image with an expired marker and removes the timer itself.
                                let expired = actual.media.contains { $0 is TelegramMediaExpiredContent }
                                let started = (actual.autoclearAttribute?.countdownBeginTime ?? 0) > 0
                                let separateTimer = actual.autoremoveAttribute?.timeout == 86400 && actual.autoremoveAttribute?.countdownBeginTime == stamp
                                tx.deleteMessages([id], forEachMedia: nil)
                                return consumed && (started || expired) && separateTimer
                            } |> deliverOnMainQueue).start(next: { queued in
                                guard queued else { mark("photo-missing-receipt"); return }
                                export("after") {
                                    archive.record(for: id) { row in
                                        guard let row, row.keptPhoto, row.photoState == .reported, row.removedAt != nil else {
                                            mark("photo-lost"); return
                                        }
                                        mark("photo-verified")
                                    }
                                }
                            })
                        }
                    })
                }
            }
        })
    }

    /// Use the real Postbox, account observer, MediaBox and encrypted store.
    /// These peers exist only in the isolated simulator account. They share a
    /// message number to catch accidental global-id lookups across channels.
    private static func verifyOtherChats(account: Account, archive: AvaArchive) {
        precondition(account.peerId == me && account.basePath.contains("/telegram-ui-tests-data/"))
        let now = Int32(Date().timeIntervalSince1970)
        let group = TelegramGroup(id: PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(500000103)),
            title: "Тестовая группа", photo: [], participantCount: 2, role: .member, membership: .Member, flags: [],
            defaultBannedRights: nil, migrationReference: nil, creationDate: now - 900, version: 1)
        func channel(_ number: Int64, forum: Bool) -> TelegramChannel {
            return TelegramChannel(id: PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(number)),
                accessHash: nil, title: forum ? "Тестовый форум" : "Тестовый канал", username: nil, photo: [],
                creationDate: now - 900, version: 1, participationStatus: .member,
                info: forum ? .group(TelegramChannelGroupInfo(flags: [])) : .broadcast(TelegramChannelBroadcastInfo(flags: [])),
                flags: forum ? [.isForum] : [], restrictionInfo: nil, adminRights: nil, bannedRights: nil, defaultBannedRights: nil,
                usernames: [], storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil,
                profileBackgroundEmojiId: nil, emojiStatus: nil, approximateBoostLevel: nil, subscriptionUntilDate: nil,
                verificationIconFileId: nil, sendPaidMessageStars: nil, linkedMonoforumId: nil)
        }
        let forum = channel(500000104, forum: true)
        let feed = channel(500000105, forum: false)
        let entries: [(PeerId, AvaChatKind, Int64?)] = [(group.id, .group, nil), (forum.id, .group, 70), (feed.id, .channel, nil)]
        let ids = entries.map { MessageId(peerId: $0.0, namespace: Namespaces.Message.Cloud, id: 700) }
        let photoData = try! Data(contentsOf: Bundle.main.url(forResource: "Apollo17", withExtension: "jpg")!)
        let resource = LocalFileMediaResource(fileId: 30004, size: Int64(photoData.count))
        account.postbox.mediaBox.storeResourceData(resource.id, data: photoData, synchronous: true)
        let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.LocalImage, id: 404),
            representations: [TelegramMediaImageRepresentation(dimensions: PixelDimensions(width: 500, height: 500),
                resource: resource, progressiveSizes: [], immediateThumbnailData: nil)],
            immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
        func sample(_ index: Int, edit: Bool) -> StoreMessage {
            let attributes: [MessageAttribute] = edit ? [EditedMessageAttribute(date: now - 300, isHidden: false)] : []
            return StoreMessage(id: ids[index], customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: entries[index].2,
                timestamp: now - 500, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: index == 2 ? feed.id : partner, text: (edit ? "После " : "До ") + String(index),
                attributes: attributes, media: [image])
        }
        let _ = (account.postbox.transaction { tx -> Void in
            tx.updatePeersInternal([group, forum, feed]) { _, peer in peer }
            let _ = tx.addMessages(entries.indices.map { sample($0, edit: false) }, location: .Random)
            // Both the edit and the delete happen before this transaction commits.
            for index in entries.indices {
                tx.updateMessage(ids[index]) { _ in .update(sample(index, edit: true)) }
            }
            tx.deleteMessages(ids, forEachMedia: nil)
            precondition(ids.allSatisfy { !tx.messageExists(id: $0) })
        } |> deliverOnMainQueue).start(next: { _ in
            archive.list(peer: nil) { result in
                guard case let .success(items) = result else { mark("community-vault-error"); return }
                for index in entries.indices {
                    let (peer, kind, topic) = entries[index]
                    guard let row = items.first(where: { $0.key.peer == peer.toInt64() && $0.key.number == 700 }),
                          row.chatKind == kind, row.thread == topic, row.removedAt != nil,
                          row.versions.map(\.text) == ["До " + String(index), "После " + String(index)],
                          row.versions.allSatisfy({ $0.attachments.first?.isStored == true }) else {
                        mark("community-mismatch-" + String(index))
                        return
                    }
                }
                mark("communities-verified")
                verifyPhotoState(account: account, archive: archive, image: image, bytes: photoData)
            }
        })
    }
}
