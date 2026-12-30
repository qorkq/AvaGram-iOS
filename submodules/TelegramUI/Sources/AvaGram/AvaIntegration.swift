#if canImport(TelegramCore) && canImport(AccountContext)
import Foundation
import UIKit
import TelegramCore
import AccountContext
import PeerMessagesMediaPlaylist
import ChatInterfaceState
import ChatPresentationInterfaceState

extension AccountContextImpl: AvaArchiveProviding {
    func showAvaSettings(chat: AvaPanel.Chat? = nil, record: AvaRecord? = nil, from: UIViewController? = nil, onUpdate: @escaping () -> Void = {}) {
        guard let archive = self.avaArchive, let root = from ?? AvaCallScreen.top() else { return }
        var presenter = root
        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
        if presenter is UIAlertController || presenter is AvaCallScreen { return }
        if let navigation = presenter as? UINavigationController, navigation.viewControllers.first is AvaPanel { return }
        let panel = AvaPanel(archive: archive, chat: chat, initialRecord: record, onUpdate: onUpdate)
        let navigation = UINavigationController(rootViewController: panel)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.prefersGrabberVisible = true
        presenter.present(navigation, animated: true)
    }
}

extension ChatControllerImpl {
    /// Old vault entries have no Postbox id to reply to. Compose a standard
    /// editable quote instead of submitting a dangling server reply reference.
    func avaDeletedMenu(_ marker: AvaDeletedMessageAttribute, message: EngineRawMessage, at point: CGPoint?) {
        guard let context = self.context as? AccountContextImpl, let archive = context.avaArchive,
              marker.archive === archive, let row = marker.record, row.key.peer == self.chatLocation.peerId?.toInt64(),
              !row.viewOnce, row.chatKind != .secret, !message.isCopyProtected(),
              !self.presentationInterfaceState.copyProtectionEnabled,
              canSendMessagesToChat(self.presentationInterfaceState),
              self.presentationInterfaceState.interfaceState.editMessage == nil,
              let root = self.viewIfLoaded?.window?.rootViewController else {
            self.openAvaDeleted(marker, message: message, play: false)
            return
        }
        let peer = self.chatLocation.peerId
        let thread = self.chatLocation.threadId
        var host = root
        while let next = host.presentedViewController, !next.isBeingDismissed { host = next }
        guard host.presentedViewController == nil, !(host is UIAlertController) else { return }
        let menu = UIAlertController(title: "Удалённое сообщение", message: nil, preferredStyle: .actionSheet)
        menu.addAction(UIAlertAction(title: "Ответить с цитатой", style: .default) { [weak self, weak archive] _ in
            archive?.lookup(row.key) { [weak self] fresh in
                guard let self, self.viewIfLoaded?.window != nil, self.chatLocation.peerId == peer,
                      self.chatLocation.threadId == thread, let fresh, fresh.key == row.key, !fresh.viewOnce,
                      fresh.removedAt != nil, !self.presentationInterfaceState.copyProtectionEnabled,
                      self.presentationInterfaceState.interfaceState.editMessage == nil,
                      canSendMessagesToChat(self.presentationInterfaceState) else { return }
                let draft = self.presentationInterfaceState.interfaceState.composeInputState
                guard let quote = fresh.replyExcerpt(draftLength: draft.content.length) else {
                    root.avaAlert("Недостаточно места для цитаты", "Сократите черновик и попробуйте ещё раз.")
                    return
                }
                let text = ChatInputContent(blocks: [.paragraph(ChatInputParagraph(runs: [ChatInputRun(text: quote)]))])
                var content = draft.content
                if content.blocks.isEmpty { content.blocks.append(.paragraph(ChatInputParagraph())) }
                content.blocks.insert(.blockQuote(ChatInputBlockQuote(content: text, collapsed: false)), at: 0)
                let input = ChatTextInputState(content: content, selectionRange: content.length ..< content.length)
                self.updateTextInputState(input)
                self.activateInput(type: .text)
            }
        })
        menu.addAction(UIAlertAction(title: row.isEdited ? "История изменений" : "Открыть в архиве", style: .default) { [weak self] _ in
            self?.openAvaDeleted(marker, message: message, play: false)
        })
        menu.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        menu.popoverPresentationController?.sourceView = self.view
        let anchor = point ?? CGPoint(x: self.view.bounds.midX, y: self.view.bounds.midY)
        menu.popoverPresentationController?.sourceRect = CGRect(origin: anchor, size: CGSize(width: 1, height: 1))
        host.present(menu, animated: true)
    }

    /// Make the opt-in discoverable before the first open. Cancel does not
    /// consume the message, and an explicit choice is never asked for again.
    func offerAvaViewOnce(_ message: EngineRawMessage, resume: @escaping () -> Void) -> Bool {
        guard message.minAutoremoveOrClearTimeout == viewOnceTimeout,
              let archive = (self.context as? AccountContextImpl)?.avaArchive, archive.options.shouldOfferViewOnce,
              archive.eligibleForViewOnce(message, cache: self.contentData?.state.peerView?.cachedData),
              let root = self.viewIfLoaded?.window?.rootViewController else { return false }
        var presenter = root
        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
        guard !(presenter is UIAlertController), presenter.viewIfLoaded?.window != nil else { return false }
        let prompt = UIAlertController(title: "Сохранять одноразовые медиа?",
            message: "В ручном режиме только «Сжечь» отправляет отметку об открытии фото. Копию можно скачать даже после этого. Нужно согласие отправителя. Функция нарушает п. 1.4 правил Telegram API и может привести к ограничению доступа.",
            preferredStyle: .alert)
        func choose(_ enabled: Bool, hold: Bool = false) {
            var next = archive.options
            next.allowViewOnce = enabled
            next.privacy.manualBurn = hold
            next.viewOnceChoiceMade = true
            archive.setOptions(next)
            DispatchQueue.main.async { resume() }
        }
        prompt.addAction(UIAlertAction(title: "Сохранять и сжигать фото вручную", style: .default) { _ in choose(true, hold: true) })
        prompt.addAction(UIAlertAction(title: "Сохранять с отметкой о просмотре", style: .default) { _ in choose(true) })
        prompt.addAction(UIAlertAction(title: "Открывать без сохранения", style: .default) { _ in choose(false) })
        prompt.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        presenter.present(prompt, animated: true)
        return true
    }

    func openAvaHistory(_ message: EngineRawMessage, expired: Bool) {
        guard let context = self.context as? AccountContextImpl, let archive = context.avaArchive,
              self.chatLocation.peerId == message.id.peerId,
              archive.permitsHistory(message, cache: self.contentData?.state.peerView?.cachedData) else { return }
        archive.record(for: message.id) { [weak self, weak context] row in
            guard let self, let context, self.chatLocation.peerId == message.id.peerId,
                  let root = self.viewIfLoaded?.window?.rootViewController else { return }
            self.view.endEditing(true)
            guard let row, expired ? row.viewOnce : row.isEdited else {
                var presenter = root
                while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
                if presenter.presentedViewController == nil {
                    presenter.avaAlert(expired ? "Копии нет" : "Предыдущих версий нет", expired
                        ? "Сохранить можно только медиа, открытое на этом iPhone при включённом архиве."
                        : "На этот iPhone не поступала более ранняя версия сообщения или закончился срок её хранения.")
                }
                return
            }
            context.showAvaSettings(record: row, from: root)
        }
    }

    func openAvaDeleted(_ marker: AvaDeletedMessageAttribute, message: EngineRawMessage, play: Bool) {
        guard let context = self.context as? AccountContextImpl, let archive = context.avaArchive,
              marker.archive === archive, let record = marker.record,
              self.chatLocation.peerId?.toInt64() == record.key.peer,
              let root = self.view.window?.rootViewController else { return }
        self.view.endEditing(true)
        if record.viewOnce {
            if archive.options.enabled && archive.options.allowViewOnce {
                context.showAvaSettings(record: record, from: root)
            }
            return
        }
        if play, record.latest.attachments.count == 1, let file = record.latest.attachments.first, file.isStored {
            if let audio = message.media.first as? TelegramMediaFile, audio.isVoice || audio.isMusic || audio.isInstantVideo {
                // Fully local, unqueued playback uses Telegram's real waveform, seek bar,
                // proximity routing and speed controls without looking the message up on the server.
                let location = PeerMessagesPlaylistLocation.recentActions(message)
                let playlist = PeerMessagesMediaPlaylist(context: context, location: location, chatLocationContextHolder: nil)
                context.sharedContext.mediaManager.setPlaylist((context, playlist), type: audio.isMusic ? .music : .voice, control: .playback(.play))
                return
            }
            var presenter = root
            while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
            AvaOpenAttachment.open(file, record: record, archive: archive, from: presenter, source: self.view)
        } else {
            context.showAvaSettings(record: record, from: root)
        }
    }

    func presentAvaGram() {
        guard let context = self.context as? AccountContextImpl, let peer = self.chatLocation.peerId,
              let root = self.view.window?.rootViewController else { return }
        self.view.endEditing(true)
        let kind = AvaArchive.chatKind(peer, peer: self.contentData?.state.peerView?.peers[peer])
        let regular = self.contentData?.state.peerView?.peers[peer] as? TelegramSecretChat
        let recipient = regular?.regularPeerId ?? peer
        let allowCalls = recipient.namespace == Namespaces.Peer.CloudUser && recipient != context.account.peerId &&
            !recipient.isTelegramNotifications && !recipient.isVerificationCodes && !recipient.isReplies
        let binding = allowCalls ? AvaCallClient.binding(account: context.account.id.int64, peer: recipient.toInt64()) : nil
        let name = AvaArchive.displayName(self.contentData?.state.peerView?.peers[recipient], fallback: "Этот чат")
        let chat = AvaPanel.Chat(peer: peer.toInt64(), kind: kind, binding: binding, name: name)
        context.showAvaSettings(chat: chat, from: root) { [weak self] in
            if let self, self.isNodeLoaded { self.chatDisplayNode.refreshAvaScreenshotProtection() }
        }
    }
}
#endif
