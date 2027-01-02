import Foundation
import CryptoKit
import UIKit

private final class FixtureArchive: AvaArchiveAccess {
    private let owner = UUID()
    func mediaInventory(peer: Int64?, completion: @escaping (Result<AvaStorageSnapshot, Error>) -> Void) {
        list(peer: peer) { result in
            completion(result.map { AvaStorageSnapshot(owner: self.owner, peer: peer, rows: $0) })
        }
    }

    func removeMedia(_ snapshot: AvaStorageSnapshot, kinds: Set<AvaMediaKind>,
                     completion: @escaping (Result<AvaStorageAmount, Error>) -> Void) {
        completion(.failure(CocoaError(.userCancelled)))
    }
    var options: AvaArchiveOptions = {
        var value = AvaArchiveOptions()
        value.lock = false
        value.allowViewOnce = true
        return value
    }()

    func setOptions(_ options: AvaArchiveOptions) { self.options = options }
    func list(peer: Int64?, completion: @escaping (Result<[AvaRecord], Error>) -> Void) {
        let photo = AvaAttachment(resource: "sample", name: "Озеро.jpg", kind: "Фото", bytes: 1900544)
        let now: Int32 = 1_798_500_000
        let examples = ["Встречаемся в субботу у причала. Захвати термос, если сможешь.",
                        "Расписание на выходные", "Здесь очень красиво", "Позвоню, как доберусь."]
        let names = ["Аня", "Михаил", "Вера", "Алексей"]
        let records = examples.enumerated().map { index, text -> AvaRecord in
            let key = AvaMessageKey(peer: peer ?? Int64(index), namespace: 0, number: Int32(index))
            let timestamp = now - Int32(index * 4800)
            var edits = [AvaRevision(text: text, editedAt: timestamp, attachments: index == 0 || index == 2 ? [photo] : [])]
            if index == 0 {
                edits.append(AvaRevision(text: "Встречаемся в субботу у причала. Термос я возьму.", editedAt: timestamp + 30, attachments: [photo]))
                edits.append(AvaRevision(text: "Встречаемся в воскресенье у причала. Термос я возьму.", editedAt: timestamp + 60, attachments: [photo]))
            }
            if index == 1 { edits[0].attachments = [AvaAttachment(resource: "doc", name: "План.pdf", kind: "Файл", bytes: 89023)] }
            let date = Date(timeIntervalSince1970: Double(timestamp + 120))
            return AvaRecord(key: key, chat: names[index], sender: names[index], sentAt: timestamp,
                             group: nil, viewOnce: index == 2, versions: edits, removedAt: index == 3 ? nil : date, capturedAt: date,
                             photoState: index == 2 ? .reported : nil)
        }
        completion(.success(records))
    }
    func erase(_ key: AvaMessageKey, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
    func clear(peer: Int64?, completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
    func export(_ id: AvaMessageKey, item: AvaAttachment, completion: @escaping (Result<URL, Error>) -> Void) { completion(.failure(CocoaError(.fileNoSuchFile))) }
}

@main
final class VisualDelegate: UIResponder, UIApplicationDelegate {
    static func checkFixture(_ host: String, device: AvaWire.Device?) async throws {
        guard device == nil else { throw AvaCallTransport.Failure.busy }
        try await Task.sleep(nanoseconds: 900_000_000)
        guard host == "next.example.org" || host == AvaWire.defaultHost else {
            throw AvaCallTransport.Failure.identity
        }
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Preview", sessionRole: session.role)
        configuration.delegateClass = VisualScene.self
        return configuration
    }
}

final class VisualScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let fixture = FixtureArchive()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let panel = AvaPanel(archive: fixture, chat: nil, onUpdate: {})
        let navigation = UINavigationController(rootViewController: panel)
        window.rootViewController = navigation
        self.window = window
        window.makeKeyAndVisible()
        window.overrideUserInterfaceStyle = .light
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let started = ProcessInfo.processInfo.systemUptime
        var diagnostics = ""
        var failed = false
        func note(_ phase: String, failure: Bool = false) {
            failed = failed || failure
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let visible = navigation.visibleViewController.map { String(describing: type(of: $0)) } ?? "none"
            let status = failure ? "FAIL" : "STEP"
            diagnostics += String(format: "%.3f", elapsed) + " \(status) \(phase) \(visible)\n"
            try? Data(diagnostics.utf8).write(to: directory.appendingPathComponent("qa-progress"), options: .atomic)
        }
        // Space steps relative to the preceding UI action. On first boot a
        // blocked main thread must not execute several queued taps at once.
        var steps: [(time: Double, waitForDismissal: Bool, waitForServer: Bool, action: () -> Void)] = []
        func step(_ time: Double, afterDismissal: Bool = false, afterServer: Bool = false, _ action: @escaping () -> Void) {
            steps.append((time, afterDismissal, afterServer, action))
        }
        note("launch")
        step(1.4) {
            guard panel.tableView.numberOfSections == 5 else { note("main panel", failure: true); return }
            panel.tableView.scrollToRow(at: IndexPath(row: 2, section: 3), at: .bottom, animated: true)
        }
        step(2.6) {
            window.overrideUserInterfaceStyle = .dark
            panel.tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: true)
        }
        step(3.8) {
            if panel.tableView.numberOfSections == 5 { panel.tableView(panel.tableView, didSelectRowAt: IndexPath(row: 0, section: 1)) }
        }
        step(5.2) {
            guard let list = navigation.topViewController as? AvaRecordList, list.tableView.numberOfRows(inSection: 0) == 3 else {
                note("records", failure: true); return
            }
            list.tableView(list.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
        }
        step(6.6) {
            guard let detail = navigation.topViewController as? AvaRecordDetail,
                  let download = detail.navigationItem.rightBarButtonItems?.last,
                  download.accessibilityLabel == "Сохранить вложение",
                  let action = download.action, let target = download.target else {
                note("no save button", failure: true); return
            }
            if !UIApplication.shared.sendAction(action, to: target, from: download, for: nil) {
                note("export action not handled", failure: true)
            }
        }
        var exportVerified = false
        step(7.8) {
            guard let sheet = (navigation.presentedViewController ?? navigation.topViewController?.presentedViewController) as? UIAlertController,
                  sheet.actions.compactMap({ $0.title }) == ["Сохранить в «Фото»", "Сохранить в «Файлы»", "Поделиться…", "Отмена"] else {
                note("export menu", failure: true); return
            }
            exportVerified = true
            sheet.dismiss(animated: true)
        }
        step(8.35, afterDismissal: true) { window.overrideUserInterfaceStyle = .light }
        step(8.9) {
            guard navigation.viewControllers.count == 3 else { note("detail", failure: true); return }
            navigation.popViewController(animated: true)
        }
        step(10.2) {
            let client = AvaCallClient.shared
            let contact = AvaWire.Contact(id: "ava-test", key: "fixture")
            let call = AvaCallClient.Call(uuid: UUID(), peer: contact, video: false, caller: true, code: "4261 7503")
            call.accepted = true
            call.connectedAt = Date(timeIntervalSinceNow: -44)
            let screen = AvaCallScreen(client: client, call: call)
            screen.modalPresentationStyle = .fullScreen
            navigation.present(screen, animated: true, completion: {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { screen.ended("Звонок завершён") }
            })
        }
        step(14.5, afterDismissal: true) {
            guard navigation.topViewController is AvaRecordList, navigation.presentedViewController == nil else {
                note("return to archive", failure: true); return
            }
            navigation.popViewController(animated: true)
        }
        func enter(_ controller: UITableViewController?, _ section: Int, _ row: Int, _ label: String) {
            guard let controller, navigation.topViewController === controller, controller.tableView.numberOfSections > section,
                  controller.tableView.numberOfRows(inSection: section) > row else { note(label, failure: true); return }
            controller.tableView(controller.tableView, didSelectRowAt: IndexPath(row: row, section: section))
        }
        step(15.4) { enter(panel, 1, 2, "rules") }
        step(16.6) {
            guard let rules = navigation.topViewController as? AvaAdvancedSettings else { note("no rules", failure: true); return }
            rules.tableView.scrollToRow(at: IndexPath(row: 4, section: 3), at: .bottom, animated: true)
        }
        step(17.8) { enter(navigation.topViewController as? AvaAdvancedSettings, 2, 1, "cellular") }
        step(19.0) {
            guard let types = navigation.topViewController as? AvaAdvancedSettings,
                  types.tableView.numberOfRows(inSection: 1) == 8 else { note("formats", failure: true); return }
            enter(types, 0, 1, "disable all")
            guard self.fixture.options.resolved(.account).types(.mobile).isEmpty,
                  self.fixture.options.resolved(.account).types(.wifi).count == 8 else { note("mobile leaked into wifi", failure: true); return }
            types.tableView.scrollToRow(at: IndexPath(row: 0, section: 2), at: .bottom, animated: true)
        }
        step(20.3) { navigation.popViewController(animated: true) }
        step(21.5) { enter(navigation.topViewController as? AvaAdvancedSettings, 3, 4, "exceptions") }
        step(22.7) { enter(navigation.topViewController as? AvaAdvancedSettings, 1, 0, "peer rule") }
        step(23.9) {
            guard let rules = navigation.topViewController as? AvaAdvancedSettings, rules.title == "Правила чата",
                  let cell = rules.tableView.cellForRow(at: IndexPath(row: 0, section: 0)),
                  (cell.contentConfiguration as? UIListContentConfiguration)?.text == "Алексей" else {
                note("chat rules", failure: true)
                return
            }
            navigation.popToRootViewController(animated: true)
        }
        step(24.65) { window.overrideUserInterfaceStyle = .dark }
        step(25.4) { enter(panel, 2, 0, "ghost") }
        step(26.4) {
            guard navigation.topViewController?.title == "Режим призрака" else { note("ghost page", failure: true); return }
            navigation.popViewController(animated: true)
        }
        step(27.5) { enter(panel, 2, 1, "media") }
        step(28.7) {
            guard let media = navigation.topViewController as? AvaAdvancedSettings, media.title == "Медиа и снимки" else {
                note("media page", failure: true); return
            }
            media.tableView.scrollToRow(at: IndexPath(row: 2, section: 3), at: .bottom, animated: true)
        }
        step(30.0) { navigation.popToRootViewController(animated: true) }
        step(31.3) { enter(panel, 1, 0, "archive again") }
        step(32.6) {
            guard let list = navigation.topViewController as? AvaRecordList,
                  let toggle = list.tableView.tableHeaderView?.subviews.compactMap({ $0 as? UISegmentedControl }).first,
                  toggle.numberOfSegments == 4, toggle.titleForSegment(at: 2) == "1 раз" else {
                note("once segment missing", failure: true); return
            }
            toggle.selectedSegmentIndex = 2
            toggle.sendActions(for: .valueChanged)
        }
        step(33.9) {
            guard let list = navigation.topViewController as? AvaRecordList,
                  list.tableView.numberOfRows(inSection: 0) == 1 else {
                note("missing kept original", failure: true); return
            }
            enter(list, 0, 0, "original after receipt")
        }
        step(35.3) {
            guard let detail = navigation.topViewController as? AvaRecordDetail,
                  let footer = detail.tableView(detail.tableView, titleForFooterInSection: 0),
                  footer.contains("копия в AvaGram"),
                  let download = detail.navigationItem.rightBarButtonItems?.last,
                  download.accessibilityLabel == "Сохранить вложение",
                  let action = download.action, let target = download.target,
                  UIApplication.shared.sendAction(action, to: target, from: download, for: nil) else {
                note("export original after receipt", failure: true); return
            }
        }
        step(36.7) {
            guard let sheet = navigation.presentedViewController as? UIAlertController,
                  sheet.actions.compactMap({ $0.title }) == ["Сохранить в «Фото»", "Сохранить в «Файлы»", "Поделиться…", "Отмена"] else {
                note("unexpected actions after receipt", failure: true); return
            }
            note("kept photo can be exported")
            sheet.dismiss(animated: true)
        }
        step(38.1, afterDismissal: true) { navigation.popToRootViewController(animated: true) }
        func serverRow(_ section: Int, _ row: Int) -> UITableViewCell? {
            guard let editor = navigation.topViewController as? AvaCallServerController,
                  editor.tableView.numberOfRows(inSection: section) > row else { return nil }
            return editor.tableView.cellForRow(at: IndexPath(row: row, section: section))
        }
        func typeAddress(_ value: String, focus: Bool = false) {
            guard let field = serverRow(0, 0)?.contentView.subviews.compactMap({ $0 as? UITextField }).first else {
                note("server field", failure: true); return
            }
            if focus { field.becomeFirstResponder() }
            field.text = value
            field.sendActions(for: .editingChanged)
            if let editor = navigation.topViewController as? AvaCallServerController {
                if editor.tableView.numberOfRows(inSection: 1) != 0 ||
                    editor.tableView.visibleCells.contains(where: {
                        !$0.isHidden && ["AvaCall.hostError", "AvaCall.hostSuccess"].contains($0.accessibilityIdentifier ?? "")
                    }) || (focus && !field.isFirstResponder) {
                    note("stale server result or lost field focus", failure: true)
                }
            }
        }
        func testAddress(_ value: String) {
            typeAddress(value)
            enter(navigation.topViewController as? AvaCallServerController, 0, 1, "verify server")
        }
        step(39.6) {
            window.overrideUserInterfaceStyle = .light
            panel.tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: false)
            enter(panel, 0, 1, "open server")
        }
        step(40.95) {
            guard serverRow(0, 1)?.accessibilityIdentifier == "AvaCall.verifyHost" else {
                note("server settings hidden", failure: true); return
            }
            testAddress("https://voice.example.org/path")
        }
        step(42.3) {
            guard serverRow(1, 0)?.accessibilityIdentifier == "AvaCall.hostError",
                  AvaWire.host == AvaWire.defaultHost else { note("invalid address", failure: true); return }
            typeAddress("other.example.org", focus: true)
        }
        step(43.1) { enter(navigation.topViewController as? AvaCallServerController, 0, 1, "verify while editing") }
        step(44.85, afterServer: true) {
            guard serverRow(1, 0)?.accessibilityIdentifier == "AvaCall.hostError",
                  AvaWire.host == AvaWire.defaultHost else { note("untrusted domain", failure: true); return }
            window.overrideUserInterfaceStyle = .dark
        }
        step(45.7) { testAddress(" HTTPS://Next.Example.ORG/ ") }
        step(47.95, afterServer: true) {
            guard serverRow(1, 0)?.accessibilityIdentifier == "AvaCall.hostSuccess",
                  serverRow(2, 0) != nil, AvaWire.host == "next.example.org" else { note("domain switch", failure: true); return }
            note("new host saved")
            enter(navigation.topViewController as? AvaCallServerController, 2, 0, "restore domain")
        }
        step(50.2, afterServer: true) {
            guard AvaWire.host == AvaWire.defaultHost, serverRow(1, 0)?.accessibilityIdentifier == "AvaCall.hostSuccess",
                  serverRow(2, 0) == nil else { note("reset server", failure: true); return }
            window.overrideUserInterfaceStyle = .light
        }
        step(51.6) { testAddress("next.example.org") }
        step(51.85) { navigation.popToRootViewController(animated: true) }
        step(53.5) {
            if AvaWire.host != AvaWire.defaultHost { note("late server change", failure: true) }
            note("switch verified, previous domain restored, abandoned probe cancelled")
            enter(panel, 1, 0, "archive search")
        }
        step(54.7) {
            guard let list = navigation.topViewController as? AvaRecordList,
                  let search = list.navigationItem.searchController else { note("missing archive search", failure: true); return }
            search.searchBar.text = "захвати"
            list.updateSearchResults(for: search)
        }
        step(55.8) {
            guard let list = navigation.topViewController as? AvaRecordList,
                  list.tableView.numberOfRows(inSection: 0) == 1,
                  let row = list.tableView.cellForRow(at: IndexPath(row: 0, section: 0))?.contentConfiguration as? UIListContentConfiguration,
                  row.secondaryText?.contains("Версия 1 из 3") == true, row.secondaryText?.contains("Захвати") == true else {
                note("wrong matched revision", failure: true); return
            }
            enter(list, 0, 0, "open previous text")
        }
        step(57.0) {
            guard let detail = navigation.topViewController as? AvaRecordDetail else { note("revision missing", failure: true); return }
            detail.tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: true)
        }
        step(58.1) { enter(navigation.topViewController as? AvaRecordDetail, 0, 2, "compare edits") }
        step(59.3) {
            guard let compare = navigation.topViewController as? AvaEditComparison,
                  let toggle = compare.tableView.tableHeaderView?.subviews.compactMap({ $0 as? UISegmentedControl }).first else {
                note("comparison missing", failure: true); return
            }
            toggle.selectedSegmentIndex = 1
            toggle.sendActions(for: .valueChanged)
        }
        step(60.4) { window.overrideUserInterfaceStyle = .dark }
        step(61.5) { navigation.popToRootViewController(animated: true) }
        step(62.6) { panel.tableView.scrollToRow(at: IndexPath(row: 3, section: 3), at: .bottom, animated: true) }
        step(63.9) { enter(panel, 3, 2, "storage breakdown") }
        step(65.0) {
            guard let usage = navigation.topViewController as? AvaStorageController,
                  usage.tableView.numberOfSections == 3, usage.tableView.numberOfRows(inSection: 1) == 2 else {
                note("storage categories", failure: true); return
            }
            enter(usage, 1, 0, "select photographs")
        }
        step(66.0) { window.overrideUserInterfaceStyle = .light }
        step(67.1) { enter(navigation.topViewController as? AvaStorageController, 2, 0, "review deletion") }
        step(68.3) {
            guard let alert = navigation.presentedViewController as? UIAlertController,
                  alert.actions.contains(where: { $0.style == .cancel }),
                  alert.message?.contains("Файлов · 1 ") == true else { note("incorrect removal preview", failure: true); return }
            alert.dismiss(animated: true)
        }
        step(69.25) { navigation.popToRootViewController(animated: true) }
        var rulesMenu: AvaLiveMenu?
        var rulesStore: AvaRuleStore?
        var nextMenuRevision: Data?
        step(70.55) {
            panel.tableView.scrollToRow(at: IndexPath(row: 0, section: 4), at: .bottom, animated: true)
        }
        step(71.65) { enter(panel, 4, 0, "updates") }
        step(73.1) {
            guard let alert = navigation.presentedViewController as? UIAlertController,
                  alert.title == "Обновления AvaGram", alert.message?.contains("нет открытого ключа") == true else {
                note("offline fallback", failure: true); return
            }
            alert.dismiss(animated: true)
        }
        step(74.3, afterDismissal: true) {
            do {
                let key = Curve25519.Signing.PrivateKey()
                let now = Int(Date().timeIntervalSince1970)
                let items: [[String: Any]] = [
                    ["action": "control", "key": "quoteCharacters", "choices": [80, 120, 200, 320, 480], "title": "Длина цитаты", "detail": "Максимальное число символов исходного сообщения."],
                    ["action": "control", "key": "quoteAuthorStyle", "choices": [0, 1, 2], "title": "Автор цитаты", "detail": ""],
                    ["action": "preset", "title": "Короткие цитаты", "detail": "До 80 символов, без значков вложений.", "values": ["quoteCharacters": 80, "quoteMediaIcons": 0]],
                    ["action": "guide", "title": "Ответ на удалённое сообщение", "detail": "Проведите влево по сообщению. Для просмотра истории удерживайте его."]
                ]
                let other: [[String: Any]] = [
                    ["action": "control", "key": "deletedOpacity", "choices": [70, 82, 90, 100], "title": "Непрозрачность удалённых", "detail": ""],
                    ["action": "control", "key": "ringbackTone", "choices": [0, 1, 2], "title": "Гудки при вызове", "detail": ""],
                    ["action": "downloads", "title": "Правила загрузки", "detail": "Перейти к настройкам медиа"]
                ]
                let groups: [[String: Any]] = [
                    ["title": "Ответы", "footer": "Выбранные значения сохраняются на этом iPhone.", "items": items],
                    ["title": "Чаты и звонки", "footer": "", "items": other]
                ]
                let object: [String: Any] = ["schema": 1, "revision": 4, "minimumBuild": 1, "maximumBuild": 10,
                    "issuedAt": now - 60, "expiresAt": now + 3600, "note": "Пример", "settings": ["quoteCharacters": 200], "groups": groups]
                let payload = try JSONSerialization.data(withJSONObject: object)
                let signature = try key.signature(for: Data("AvaGram/rules/v1\n".utf8) + payload)
                let store = AvaRuleStore(key: key.publicKey.rawRepresentation, build: 1, defaults: .standard)
                let data = try JSONEncoder().encode(["payload": payload, "signature": signature])
                guard store.accept(data) == .updated else { note("verify catalog", failure: true); return }
                var next = object
                next["revision"] = 5
                next["settings"] = ["quoteCharacters": 320, "deletedOpacity": 90]
                var changed = groups
                changed[1]["title"] = "Оформление и звонки"
                next["groups"] = changed
                let updated = try JSONSerialization.data(withJSONObject: next)
                let proof = try key.signature(for: Data("AvaGram/rules/v1\n".utf8) + updated)
                nextMenuRevision = try JSONEncoder().encode(["payload": updated, "signature": proof])
                let menu = AvaLiveMenu(store: store) { _ in note("unexpected routing", failure: true) }
                rulesStore = store
                rulesMenu = menu
                navigation.pushViewController(menu, animated: true)
            } catch { note("create fixture", failure: true) }
        }
        step(75.65) { enter(rulesMenu, 0, 0, "quote control") }
        step(77.0) {
            guard let sheet = navigation.presentedViewController as? UIAlertController,
                  sheet.actions.count == 6, sheet.actions.contains(where: { $0.title == "200  ✓" }) else {
                note("current quote length", failure: true); return
            }
            sheet.dismiss(animated: true)
        }
        step(78.0, afterDismissal: true) {
            window.overrideUserInterfaceStyle = .dark
            guard let store = rulesStore, store.localChoices.isEmpty, store.choose([.quoteCharacters: 80, .quoteMediaIcons: 0], revision: 4) else {
                note("preset values", failure: true); return
            }
            NotificationCenter.default.post(name: AvaLiveUpdates.changed, object: nil)
        }
        step(79.4) {
            guard let menu = rulesMenu, menu.navigationItem.rightBarButtonItem?.accessibilityLabel == "Сбросить мой выбор",
                  menu.tableView.cellForRow(at: IndexPath(row: 2, section: 0))?.accessoryType == .checkmark else {
                note("preset checkmark", failure: true); return
            }
            enter(menu, 0, 2, "preset changes")
        }
        step(80.7) {
            guard let alert = navigation.presentedViewController as? UIAlertController,
                  alert.message?.contains("Длина цитаты · 80") == true, alert.message?.contains("Значки вложений · Нет") == true else {
                note("preset preview", failure: true); return
            }
            alert.dismiss(animated: true)
        }
        step(81.8, afterDismissal: true) {
            guard rulesStore?.current[.quoteCharacters] == 80 else { note("cancel changed values", failure: true); return }
            guard let update = nextMenuRevision, rulesStore?.accept(update) == .updated else {
                note("accept a newer menu", failure: true); return
            }
            NotificationCenter.default.post(name: AvaLiveUpdates.changed, object: nil)
        }
        step(83.1) {
            guard let menu = rulesMenu, let store = rulesStore, store.current.revision == 5,
                  store.current[.quoteCharacters] == 80, store.current[.deletedOpacity] == 90,
                  !store.choose([.quoteCharacters: 120], revision: 4),
                  menu.tableView(menu.tableView, titleForHeaderInSection: 1) == "Оформление и звонки",
                  menu.tableView.cellForRow(at: IndexPath(row: 2, section: 0))?.accessoryType == .checkmark else {
                note("live menu replaced an override or accepted stale input", failure: true); return
            }
            note("verified live menu and preserved user choices")
            navigation.popToRootViewController(animated: true)
        }
        step(84.5) {
            func finish(attempt: Int) {
                if navigation.presentedViewController != nil && attempt < 16 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { finish(attempt: attempt + 1) }
                    return
                }
                let success = !failed && exportVerified && navigation.viewControllers.count == 1 &&
                    navigation.topViewController === panel && navigation.presentedViewController == nil
                note("return to settings", failure: !success)
                let url = directory.appendingPathComponent(success ? "qa-ok" : "qa-failed")
                try? Data("panels-archive-export-call-rules-privacy".utf8).write(to: url, options: .atomic)
            }
            finish(attempt: 0)
        }
        let sequence = steps
        func run(_ index: Int) {
            guard index < sequence.count else { return }
            let current = sequence[index]
            let delay = current.time - (index == 0 ? 0 : sequence[index - 1].time)
            func perform(_ attempts: Int) {
                // A slow simulator may need several seconds for the initial
                // call presentation. Start the next step only after dismissal.
                // The first keyboard activation can block the simulator for
                // longer than the entire fake transport round trip. Wait for
                // the row, then check its exact outcome in the test itself.
                let dismissing = current.waitForDismissal && navigation.presentedViewController != nil
                let checking = current.waitForServer && serverRow(1, 0) == nil
                if (dismissing || checking) && attempts < 120 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { perform(attempts + 1) }
                    return
                }
                note("before step \(index + 1)")
                current.action()
                run(index + 1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { perform(0) }
        }
        DispatchQueue.main.async { run(0) }
    }
}
