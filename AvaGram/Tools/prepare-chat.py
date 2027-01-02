"""Instrument only a disposable Telegram simulator copy, never a device archive."""
import os
from pathlib import Path
import shutil
import sys

root = Path.cwd()
temporary = Path(os.environ["RUNNER_TEMP"]).resolve()
private_test = temporary.parent == Path("/private/tmp") and temporary.name.startswith("avagram-build.") and (temporary / ".avagram-chat-test").is_file()
if root != temporary / "telegram" or not (os.environ.get("GITHUB_ACTIONS") == "true" or private_test):
    sys.exit("Requires a clean ephemeral simulator checkout")
core = Path("submodules/TelegramCore/Sources/AvaGram")
ui = Path("submodules/TelegramUI/Sources")
harness = core / "AvaSimulatorChat.swift"
if harness.exists():
    sys.exit("Already prepared")
shutil.copyfile("AvaGram/Tests/SimulatorChat.swift", harness)
# The offline fixture is the sole writer for a newly-created synthetic peer.
# Register exactly its one complete-history claim, in the simulator checkout
# only. The upstream census still validates every file, including this fixture.
census = Path("submodules/Postbox/ClaimCallers.txt")
entry = "closeHistoryRange " + str(harness) + " 1"
lines = census.read_text().splitlines()
if entry in lines or harness.read_text().count("tx.closeHistoryRange(") != 1:
    sys.exit("Review the isolated peer's single history close")
lines.insert(next(i for i, line in enumerate(lines) if line.startswith("closeHistoryRange ")), entry)
census.write_text("\n".join(lines) + "\n")
def patch(filename, anchor, updated):
    file = (core.parent / filename) if filename.startswith("TelegramEngine/") else (ui / filename)
    text = file.read_text()
    if text.count(anchor) != 1:
        sys.exit("Review the Telegram launch hook in " + filename)
    file.write_text(text.replace(anchor, updated))

# Drive the shipping threshold, animation, haptic and completion code on the
# displayed bubble. Only the recognizer's phase and translation are synthetic.
bubble = Path("submodules/TelegramUI/Components/Chat/ChatMessageBubbleItemNode/Sources/ChatMessageBubbleItemNode.swift")
text = bubble.read_text()
anchor = "    @objc private func swipeToReplyGesture(_ recognizer: ChatSwipeToReplyRecognizer) {"
start = text.index(anchor)
end = text.index("    private var absoluteRect:", start)
gesture = text[start:end]
assert gesture.count("recognizer.state") == 2 and gesture.count("recognizer.translation(in: self.view)") == 2
gesture = gesture.replace("recognizer.state", "phase").replace("recognizer.translation(in: self.view)", "drag")
gesture = gesture.replace(anchor, anchor + """
        self.avaQAGesture(recognizer, phase: recognizer.state, drag: recognizer.translation(in: self.view))
    }

    public func avaQASwipe(completion: @escaping (Bool) -> Void) {
        guard let recognizer = self.replyRecognizer, recognizer.shouldBegin?() == true,
              case .reply? = self.currentSwipeAction else { completion(false); return }
        self.avaQAGesture(recognizer, phase: .began, drag: .zero)
        func advance(_ n: Int) {
            let translation = CGPoint(x: -CGFloat(n) * 5, y: 0)
            self.avaQAGesture(recognizer, phase: .changed, drag: translation)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.018) {
                if n < 16 { advance(n + 1) }
                else {
                    self.avaQAGesture(recognizer, phase: .ended, drag: translation)
                    completion(true)
                }
            }
        }
        advance(1)
    }

    private func avaQAGesture(_ recognizer: ChatSwipeToReplyRecognizer, phase: UIGestureRecognizer.State, drag: CGPoint) {""")
bubble.write_text(text[:start] + gesture + text[end:])
patch("AppDelegate.swift", "import SettingsUI", """import SettingsUI
import ChatMessageBubbleItemNode
import ChatInterfaceState
import ChatPresentationInterfaceState""")

patch("AppDelegate.swift",
      "let sharedContextSignal = currentPresentationDataAndSettings(accountManager: accountManager, systemUserInterfaceStyle: systemUserInterfaceStyle)",
      """let sharedContextSignal = AvaSimulatorChat.bootstrap(manager: accountManager, root: rootPath, encryption: encryptionParameters)
        |> mapToSignal { _ in
            return currentPresentationDataAndSettings(accountManager: accountManager, systemUserInterfaceStyle: systemUserInterfaceStyle)
        }""")
anchor = "self.mainWindow.viewController = context.rootController"
patch("AppDelegate.swift", anchor, anchor + """
                    if firstTime, isUITest, let archive = context.context.avaArchive {
                        AvaSimulatorChat.mark("ready")
                        let account = context.context.account
                        let _ = AvaSimulatorChat.populate(account).start(next: { _ in
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                context.openChatWithPeerId(peerId: AvaSimulatorChat.partner, threadId: nil, storyId: nil)
                                AvaSimulatorChat.whenVisible(ids: {
                                    var ids = Set<Int32>()
                                    for chat in self.chatsOnScreen() where chat.chatLocation.peerId == AvaSimulatorChat.partner {
                                        chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
                                            if let message = item.item?.message { ids.insert(message.id.id) }
                                        }
                                    }
                                    return ids
                                }) {
                                    if CommandLine.arguments.contains("--ava-round-qa") {
                                        AvaSimulatorChat.mark("round-before")
                                        AvaSimulatorChat.waitForCapture("round-before") {
                                            AvaSimulatorChat.deleteRound(account: account, archive: archive)
                                            func inspectRound(_ remaining: Int) {
                                                var found = false
                                                for chat in self.chatsOnScreen() where chat.chatLocation.peerId == AvaSimulatorChat.partner {
                                                    chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
                                                        if let message = item.item?.message, AvaSimulatorChat.isProjectedRound(message) {
                                                            found = true
                                                        }
                                                    }
                                                }
                                                if found {
                                                    AvaSimulatorChat.mark("round-after")
                                                } else if remaining > 0 {
                                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { inspectRound(remaining - 1) }
                                                } else {
                                                    AvaSimulatorChat.mark("timeout-round-projection")
                                                }
                                            }
                                            inspectRound(160)
                                        }
                                        return
                                    }
                                    AvaSimulatorChat.mark("before")
                                    AvaSimulatorChat.waitForCapture("before") {
                                        AvaSimulatorChat.deleteAndVerify(account: account, archive: archive)
                                        func inspectDeletion(_ attempts: Int) {
                                            var count = 0
                                            var ordinary = 0
                                            var validAlpha = true
                                            for chat in self.chatsOnScreen() where chat.chatLocation.peerId == AvaSimulatorChat.partner {
                                                chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
                                                    guard let message = item.item?.message else { return }
                                                    let deleted = message.avaDeleted != nil
                                                    if deleted { count += 1 } else { ordinary += 1 }
                                                    if abs(item.alpha - (deleted ? 0.82 : 1.0)) > 0.01 { validAlpha = false }
                                                }
                                            }
                                            if (count < 3 || ordinary == 0) && attempts > 0 {
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { inspectDeletion(attempts - 1) }
                                                return
                                            }
                                            if validAlpha && count > 0 && ordinary > 0 { AvaSimulatorChat.mark("opacity-verified") }
                                            AvaSimulatorChat.mark("visible-" + String(count))
                                            AvaSimulatorChat.mark("after")
                                            AvaSimulatorChat.waitForCapture("dark") {
                                                if let chat = self.chatsOnScreen().first(where: { $0.chatLocation.peerId == AvaSimulatorChat.partner }) {
                                                    self.avaCheckMediaAndCalls(chat)
                                                }
                                            }
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { inspectDeletion(106) }
                                    }
                                }
                            }
                        })
                    }
""")
# Skip permission prompts on the fresh simulator only. No permissions are granted.
anchor = "if let (state, modal) = requestedPermissions.first {"
patch("ApplicationContext.swift", anchor, """if CommandLine.arguments.contains("--ui-test") { return }
                """ + anchor)
anchor = "private func registerForNotifications(context: AccountContextImpl, authorize: Bool = true, completion: @escaping (Bool) -> Void = { _ in }) {"
patch("AppDelegate.swift", anchor, anchor + """
        if CommandLine.arguments.contains("--ui-test") { completion(false); return }""")

# Only structural counts from the offline fixture. This differentiates stalled
# Postbox loading from a missing view projection without logging any chat text.
anchor = "let (view, updateType, initialData) = viewData"
patch("ChatHistoryViewForLocation.swift", anchor, anchor + """
                    if chatLocation.peerId == AvaSimulatorChat.partner {
                        let count = String(view.entries.count)
                        let intro = isPossibleIntroLoaded ? "profile" : "pending"
                        let load = view.isLoading ? "waiting" : "ready"
                        AvaSimulatorChat.mark("history-" + count + "-" + intro + "-" + load)
                    }""")
anchor = "let _ = chatHistoryEntriesForViewState.swap(updatedChatHistoryEntriesForViewState)"
patch("ChatHistoryListNode.swift", anchor, anchor + """
                if chatLocation.peerId == AvaSimulatorChat.partner {
                    let count = String(filteredEntries.count)
                    let deleted = String(avaDeletedMessages.count)
                    let prefix = CommandLine.arguments.contains("--ava-round-qa") ? "round-projected-" : "projected-"
                    AvaSimulatorChat.mark(prefix + count + "-" + deleted)
                }""")

# Inspect the actual operation before its background worker can consume it.
# The offline fixture has no Telegram session or usable network endpoint.
anchor = "addSynchronizeConsumeMessageContentsOperation(transaction: transaction, messageIds: [message.id])"
patch("TelegramEngine/Messages/MarkMessageContentAsConsumedInteractively.swift", anchor, anchor + """
                            if message.id.peerId == AvaSimulatorChat.photoPeer {
                                var matching = 0
                                transaction.operationLogEnumerateEntries(peerId: message.id.peerId, tag: OperationLogTags.SynchronizeConsumeMessageContents) { entry in
                                    if let receipt = entry.contents as? SynchronizeConsumeMessageContentsOperation,
                                       receipt.messageIds.contains(message.id) { matching += 1 }
                                    return true
                                }
                                if matching == 1 { transaction.afterCommit { AvaSimulatorChat.mark("receipt-committed") } }
                            }""")

# Stop at the transport boundary. No socket, system call, camera or microphone.
anchor = "    private var foreground = true"
patch("AvaGram/AvaCallClient.swift", anchor, anchor + """
    var qaRealScreen = false""")
patch("AvaGram/AvaCallClient.swift",
      "ensureProvider().reportNewIncomingCall(with: call.uuid, update: update) {",
      "self.qaReportResult {")
anchor = "    func connect() {"
patch("AvaGram/AvaCallClient.swift", anchor, anchor + """
        if CommandLine.arguments.contains("--ui-test") { return }""")
anchor = "guard let device, let peer = device.contacts[binding] else { return false }"
patch("AvaGram/AvaCallClient.swift", anchor, anchor + """
        if CommandLine.arguments.contains("--ui-test") && !self.qaRealScreen {
            AvaSimulatorChat.mark(video ? "private-video-route" : "private-voice-route")
            return true
        }""")
with (ui / "AvaGram/AvaRingback.swift").open("a") as out:
    out.write("""
extension AvaRingback {
    var qaPlaying: Bool { player?.isPlaying == true && (player?.currentTime ?? 0) > 0.05 }
    var qaReleased: Bool { player == nil }
}
""")
with (ui / "AvaGram/AvaCallScreen.swift").open("a") as out:
    out.write("""
extension AvaCallScreen {
    var qaVisible: Bool {
        guard viewIfLoaded?.window != nil, modalPresentationStyle == .fullScreen,
              !end.isHidden, end.isEnabled, !call.accepted, !call.requestedMicrophone,
              !call.waitingForAnswerAction, !call.requested else { return false }
        return call.caller ? accept.isHidden : (call.incomingReady && !accept.isHidden && accept.isEnabled)
    }

    func qaEnd() {
        call.usingSystem = false
        end.sendActions(for: .touchUpInside)
    }
}
""")
with (ui / "AvaGram/AvaCallClient.swift").open("a") as out:
    out.write("""
extension AvaCallClient {
    private static let qaBob = AvaWire.Device(id: "qa-bob")

    private func qaReportResult(_ completion: @escaping (Error?) -> Void) {
        // Only CallKit itself is simulated. The production packet verifier,
        // report completion, presentation and controls still run as usual.
        completion(nil)
    }

    func qaScreen(caller: Bool) -> Bool {
        guard let call = live, call.caller == caller, !call.video, call.peer.id == Self.qaBob.id,
              let screen, screen.qaVisible, AvaCallScreen.top() === screen else { return false }
        return true
    }

    func qaEnd() {
        if let screen { screen.qaEnd() }
        else if let call = live { call.usingSystem = false; hangUp() }
    }

    func qaReceive() {
        guard let device, live == nil else { return }
        let bob = Self.qaBob
        let contact = try! bob.contact
        var invite = try! bob.packet(kind: "dial", call: UUID().uuidString.lowercased(),
                                      peer: device.contact, video: false)
        invite.kind = "incoming"
        invite.peer = contact.id
        invite.key = contact.key
        var invalid = invite
        invalid.signature = nil
        self.handle(invalid)
        if live == nil && screen == nil { AvaSimulatorChat.mark("invalid-incoming-rejected") }
        self.handle(invite)
        self.handle(invite)
        self.openPendingCall()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            let previous = self.screen
            self.openPendingCall()
            if let previous, self.screen === previous && self.live?.id == invite.id && self.qaScreen(caller: false) {
                AvaSimulatorChat.mark("incoming-verified")
            }
        }
    }

    func qaBind(_ binding: String?) {
        guard let binding else { self.device = nil; return }
        var alice = AvaWire.Device(id: "qa-alice")
        alice.contacts[binding] = try! Self.qaBob.contact
        self.device = alice
    }

    func qaProgress(_ binding: String, finished: @escaping () -> Void) {
        guard let peer = device?.contacts[binding], live == nil else { return }
        let call = Call(uuid: UUID(), peer: peer, video: false, caller: true, code: "0000 0000")
        call.usingSystem = true
        call.requested = true
        live = call
        updateRingback()
        let silent = call.ringback.qaReleased
        systemAudio = true
        updateRingback()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
            let played = call.ringback.qaPlaying
            call.connectedAt = Date()
            self.updateRingback()
            self.live = nil
            self.systemAudio = false
            if silent && played && call.ringback.qaReleased { AvaSimulatorChat.mark("ringback-verified") }
            finished()
        }
    }
}
""")

with (ui / "AppDelegate.swift").open("a") as out:
    out.write("""
extension AppDelegate {
    private func avaCheckMediaAndCalls(_ chat: ChatControllerImpl) {
        let manager = chat.context.sharedContext.mediaManager
        var voice: EngineRawMessage?
        chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
            if let message = item.item?.message, message.avaDeleted?.record?.key.number == 4 { voice = message }
        }
        if let voice, chat.controllerInteraction?.openMessage(voice, .init(mode: .default)) == true {
            AvaSimulatorChat.mark("voice-open")
        }
        func inspect(_ attempts: Int) {
            let _ = (manager.globalMediaPlayerState |> take(1) |> deliverOnMainQueue).startStandalone(next: { value in
                var playing = false
                if let (_, player, type) = value, case .voice = type, case let .state(state) = player {
                    let status = state.status
                    if case .playing = status.status, status.duration > 0, status.soundEnabled {
                        // Telegram extrapolates from this clock between engine updates.
                        let elapsed = status.generationTimestamp > 0 ? max(0, CACurrentMediaTime() - status.generationTimestamp) : 0
                        let progress = status.timestamp + elapsed * status.baseRate
                        playing = progress > 0.5 && progress <= status.duration + 0.5
                        if status.timestamp > 0.1 { AvaSimulatorChat.mark("voice-engine-time") }
                    }
                }
                if !playing && attempts > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { inspect(attempts - 1) }
                    return
                }
                if playing { AvaSimulatorChat.mark("voice-playing") }
                AvaSimulatorChat.mark("voice-check")
                AvaSimulatorChat.waitForCapture("voice") {
                    manager.setPlaylist(nil, type: .voice, control: .playback(.pause))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.avaCheckRouting(chat) }
                }
            })
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { inspect(30) }
    }

    private func avaCheckRouting(_ chat: ChatControllerImpl) {
        let peer = AvaSimulatorChat.partner
        let account = chat.context.account.id.int64
        let binding = AvaCallClient.binding(account: account, peer: peer.toInt64())
        let client = AvaCallClient.shared
        let unpaired = !chat.context.hasAvaCallContact(peerId: peer)
        client.qaBind(binding)
        if unpaired && chat.context.hasAvaCallContact(peerId: peer) &&
            !chat.context.hasAvaCallContact(peerId: AvaSimulatorChat.photoPeer) &&
            client.contact(for: AvaCallClient.binding(account: account &+ 1, peer: peer.toInt64())) == nil {
            AvaSimulatorChat.mark("pair-isolation")
        }
        if let cache = chat.contentData?.state.peerView?.cachedData as? CachedUserData,
           cache.callsPrivate && !cache.voiceCallsAvailable && !cache.videoCallsAvailable {
            AvaSimulatorChat.mark("telegram-calls-disabled")
        }
        client.qaProgress(binding) {
            chat.controllerInteraction?.callPeer(peer, false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                chat.controllerInteraction?.callPeer(peer, true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.avaCheckDirectCalls(chat)
            }
        }
    }

    private func avaCheckDirectCalls(_ chat: ChatControllerImpl) {
        let client = AvaCallClient.shared
        client.qaRealScreen = true
        AvaSimulatorChat.mark("quick")
        AvaSimulatorChat.waitForCapture("quick") {
            if let item = chat.avaQuickCallItem, item.accessibilityIdentifier == "AvaCall.quickVoice",
               chat.navigationItem.rightBarButtonItems?.contains(where: { $0 === item }) == true,
               let action = item.action, UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil) {
                AvaSimulatorChat.mark("quick-action")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if client.qaScreen(caller: true) { AvaSimulatorChat.mark("quick-verified") }
                AvaSimulatorChat.mark("quick-open")
                AvaSimulatorChat.waitForCapture("quick-open") {
                    client.qaEnd()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                        self.avaCheckIncomingCall(chat)
                    }
                }
            }
        }
    }

    private func avaCheckIncomingCall(_ chat: ChatControllerImpl) {
        let client = AvaCallClient.shared
        client.qaReceive()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            AvaSimulatorChat.mark("incoming-open")
            AvaSimulatorChat.waitForCapture("incoming-open") {
                client.qaEnd()
                client.qaRealScreen = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                    if client.live == nil && !(AvaCallScreen.top() is AvaCallScreen) {
                        AvaSimulatorChat.mark("decline-verified")
                    }
                    self.avaCheckProfile(chat, paired: true)
                }
            }
        }
    }

    private func avaCheckProfile(_ chat: ChatControllerImpl, paired: Bool) {
        let name = paired ? "paired" : "unpaired"
        chat.navigationButtonAction(.openChatInfo(expandAvatar: false, section: nil))
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            AvaSimulatorChat.mark(name)
            AvaSimulatorChat.waitForCapture(name) {
                _ = chat.navigationController?.popToViewController(chat, animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    if paired {
                        AvaCallClient.shared.qaBind(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                            if chat.avaQuickCallItem == nil {
                                AvaSimulatorChat.mark("quick-removed")
                            }
                            AvaSimulatorChat.mark("unlinked")
                            AvaSimulatorChat.waitForCapture("unlinked") {
                                self.avaCheckProfile(chat, paired: false)
                            }
                        }
                    } else {
                        self.avaCheckExtras(chat)
                    }
                }
            }
        }
    }
    private func avaCheckExtras(_ chat: ChatControllerImpl) {
        let content = ChatInputContent(blocks: [.paragraph(ChatInputParagraph(runs: [ChatInputRun(text: "Увидимся 👋")]))])
        chat.updateTextInputState(ChatTextInputState(content: content, selectionRange: content.length ..< content.length))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            var bubble: ChatMessageBubbleItemNode?
            chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
                guard let node = item as? ChatMessageBubbleItemNode, let number = item.item?.message.avaDeleted?.record?.key.number else { return }
                if number == 2 || (number == 5 && bubble == nil) { bubble = node }
            }
            guard let bubble, let target = bubble.item?.message else {
                AvaSimulatorChat.mark("timeout-quote-target")
                return
            }
            bubble.avaQASwipe { allowed in
                guard allowed else { AvaSimulatorChat.mark("timeout-quote-swipe"); return }
                AvaSimulatorChat.mark("quote-swipe")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                    let state = chat.presentationInterfaceState.interfaceState
                    if let selection = state.replyMessageSubject, selection.avaSource?.message.id == target.id,
                       chat.presentationInterfaceState.replyMessage?.avaDeleted != nil,
                       state.composeInputState.content == content, state.synchronizeableInputState?.replySubject == nil {
                        AvaSimulatorChat.verifyReply(selection.subjectModel, account: chat.context.account)
                        AvaSimulatorChat.mark("quote-verified")
                    }
                    AvaSimulatorChat.mark("quote")
                    AvaSimulatorChat.waitForCapture("quote") {
                        chat.interfaceInteraction?.setupReplyMessage(nil, nil, { _, complete in complete() })
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            let after = chat.presentationInterfaceState.interfaceState
                            if after.replyMessageSubject == nil && after.composeInputState.content == content {
                                AvaSimulatorChat.mark("quote-cancelled")
                            }
                            chat.view.endEditing(true)
                            self.avaCheckHeldMessage(chat, target: target)
                        }
                    }
                }
            }
        }
    }

    private func avaCheckHeldMessage(_ chat: ChatControllerImpl, target: EngineRawMessage) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            chat.openMessageContextMenu(message: EngineMessage(target), selectAll: false, node: ASDisplayNode(),
                                        frame: .zero, anyRecognizer: nil, location: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                var presented = chat.viewIfLoaded?.window?.rootViewController
                while let next = presented?.presentedViewController { presented = next }
                if let nav = presented as? UINavigationController, nav.topViewController is AvaRecordDetail {
                    AvaSimulatorChat.mark("history-verified")
                }
                AvaSimulatorChat.mark("history-archived")
                AvaSimulatorChat.waitForCapture("history-archived") {
                    if let nav = presented as? UINavigationController, nav.topViewController is AvaRecordDetail {
                        nav.dismiss(animated: true)
                    }
                    chat.updateTextInputState(ChatTextInputState())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { self.avaOpenExtras(chat, index: 0) }
                }
            }
        }
    }

    private func avaOpenExtras(_ chat: ChatControllerImpl, index: Int) {
        let pages = ["root", "messages", "mediaStories"]
        guard index < pages.count else {
            self.avaCheckGallery(chat)
            return
        }
        let phase = "extras-" + pages[index]
        let controller = ghostBaseSettingsController(context: chat.context, initialPage: pages[index])
        chat.navigationController?.pushViewController(controller, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            guard controller.viewIfLoaded?.window != nil else {
                AvaSimulatorChat.mark("timeout-" + phase)
                return
            }
            AvaSimulatorChat.mark(phase)
            AvaSimulatorChat.waitForCapture(phase) {
                _ = chat.navigationController?.popToViewController(chat, animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { self.avaOpenExtras(chat, index: index + 1) }
            }
        }
    }

    private func avaCheckGallery(_ chat: ChatControllerImpl) {
        var photo: EngineRawMessage?
        chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
            if let message = item.item?.message, message.avaDeleted?.record?.key.number == 5 { photo = message }
        }
        if let photo, chat.controllerInteraction?.openMessage(photo, .init(mode: .default)) == true {
            AvaSimulatorChat.mark("gallery")
        }
    }
}
""")
