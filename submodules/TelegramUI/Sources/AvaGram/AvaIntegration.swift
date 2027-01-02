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
    /// Projection IDs exist only in the chat list. Use the same gesture and
    /// composer as a normal reply, while keeping the source on this iPhone.
    func avaCanReply(to message: EngineRawMessage) -> Bool {
        guard let marker = message.avaDeleted else { return true }
        guard let archive = (self.context as? AccountContextImpl)?.avaArchive, marker.archive === archive,
              self.chatLocation.peerId == message.id.peerId,
              self.presentationInterfaceState.interfaceState.editMessage == nil,
              self.presentationInterfaceState.interfaceState.selectionState == nil,
              !self.presentationInterfaceState.copyProtectionEnabled,
              canSendMessagesToChat(self.presentationInterfaceState),
              canReplyInChat(self.presentationInterfaceState, accountPeerId: self.context.account.peerId) else { return false }
        switch self.presentationInterfaceState.mode {
        case .standard(.embedded), .inline: return false
        default: break
        }
        return AvaDeletedReply.canPrepare(message: message, account: self.context.account)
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
