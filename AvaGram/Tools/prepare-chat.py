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
def patch(filename, anchor, updated):
    file = ui / filename
    text = file.read_text()
    if text.count(anchor) != 1:
        sys.exit("Review the Telegram launch hook in " + filename)
    file.write_text(text.replace(anchor, updated))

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
                                    AvaSimulatorChat.mark("before")
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        AvaSimulatorChat.deleteAndVerify(account: account, archive: archive)
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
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
                                            if validAlpha && count > 0 && ordinary > 0 { AvaSimulatorChat.mark("opacity-verified") }
                                            AvaSimulatorChat.mark("visible-" + String(count))
                                            AvaSimulatorChat.mark("after")
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) {
                                                for chat in self.chatsOnScreen() where chat.chatLocation.peerId == AvaSimulatorChat.partner {
                                                    var voice: EngineRawMessage?
                                                    chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
                                                        if let message = item.item?.message, message.avaDeleted?.record?.key.number == 4 {
                                                            voice = message
                                                        }
                                                    }
                                                    if let voice, chat.controllerInteraction?.openMessage(voice, .init(mode: .default)) == true {
                                                        AvaSimulatorChat.mark("voice-open")
                                                        let manager = chat.context.sharedContext.mediaManager
                                                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                                                            let _ = (manager.globalMediaPlayerState |> take(1) |> deliverOnMainQueue).startStandalone(next: { value in
                                                                if let (_, player, type) = value, case .voice = type, case let .state(state) = player,
                                                                   state.status.timestamp > 0.1 {
                                                                    AvaSimulatorChat.mark("voice-playing")
                                                                }
                                                                manager.setPlaylist(nil, type: .voice, control: .playback(.pause))
                                                            })
                                                        }
                                                    }
                                                }
                                            }
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 10.5) {
                                                for chat in self.chatsOnScreen() where chat.chatLocation.peerId == AvaSimulatorChat.partner {
                                                    var photo: EngineRawMessage?
                                                    chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { item in
                                                        if let message = item.item?.message, message.avaDeleted?.record?.key.number == 5 {
                                                            photo = message
                                                        }
                                                    }
                                                    if let photo, chat.controllerInteraction?.openMessage(photo, .init(mode: .default)) == true {
                                                        AvaSimulatorChat.mark("gallery")
                                                    }
                                                }
                                            }
                                        }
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
                    AvaSimulatorChat.mark("projected-" + count + "-" + deleted)
                }""")
