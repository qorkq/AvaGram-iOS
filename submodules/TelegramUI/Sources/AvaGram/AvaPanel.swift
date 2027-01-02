import Foundation
import LocalAuthentication
import UIKit
#if canImport(TelegramCore)
import TelegramCore
#endif

extension UIViewController {
    func avaAlert(_ title: String, _ detail: String) {
        let alert = UIAlertController(title: title, message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Понятно", style: .default))
        present(alert, animated: true)
    }

    func avaConfirm(_ title: String, detail: String, button: String, destructive: Bool = false,
                    cancelled: (() -> Void)? = nil, action: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel) { _ in cancelled?() })
        alert.addAction(UIAlertAction(title: button, style: destructive ? .destructive : .default) { _ in action() })
        present(alert, animated: true)
    }
}

/// Native sheet shared by the Settings tab and the active conversation.
final class AvaPanel: UITableViewController {
    struct Chat {
        let peer: Int64
        let kind: AvaChatKind
        let binding: String?
        var name: String?
    }
    private enum Item {
        case connect, server, updates, catalog, myLink, alerts, pair, voice, video, unpair, archive, archiveAll, enabled, chat, inline
        case rules, chatRules, exceptions, privacy, ghost, lock, lifetime, capacity, usage, clear
    }
    private struct Section {
        let title: String
        let footer: String
        let rows: [Item]
    }
    private let archive: AvaArchiveAccess
    private let chat: Chat?
    private let onUpdate: () -> Void
    private var initialRecord: AvaRecord?
    private let calls = AvaCallClient.shared
    private var sections: [Section] = []
    private var authenticated = false
    private var unlocking = false
    private var authorization: LAContext?
    private var loading = false
    private var shield: UIVisualEffectView?

    init(archive: AvaArchiveAccess, chat: Chat?, initialRecord: AvaRecord? = nil, onUpdate: @escaping () -> Void) {
        self.initialRecord = initialRecord
        self.archive = archive
        self.chat = chat
        self.onUpdate = onUpdate
        super.init(style: .insetGrouped)
        title = "AvaGram"
    }
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
        navigationItem.largeTitleDisplayMode = .always
        navigationController?.navigationBar.prefersLargeTitles = true
        tableView.estimatedRowHeight = 58
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(rebuild), name: AvaCallClient.changed, object: nil)
        center.addObserver(self, selector: #selector(cover), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(uncover), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(leave), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(rebuild), name: AvaLiveUpdates.changed, object: nil)
        calls.start()
        calls.connect()
        rebuild()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        unlockIfNeeded()
    }

    @objc private func close() {
        authorization?.invalidate()
        navigationController?.presentingViewController?.dismiss(animated: true)
    }

    @objc private func cover() {
        guard shield == nil, let view = navigationController?.view else { return }
        let cover = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        cover.frame = view.bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.contentView.backgroundColor = .systemBackground
        view.addSubview(cover)
        shield = cover
    }

    @objc private func leave() {
        guard archive.options.lock else { return }
        authenticated = false
        if let root = navigationController?.presentingViewController, !(navigationController?.presentedViewController is AvaCallScreen) {
            root.dismiss(animated: false)
        }
    }

    @objc private func uncover() {
        shield?.removeFromSuperview()
        shield = nil
        if viewIfLoaded?.window != nil { unlockIfNeeded() }
    }

    private func unlockIfNeeded() {
        guard !authenticated && !unlocking else { return }
        if !archive.options.lock { unlocked(); return }
        unlocking = true
        let auth = LAContext()
        authorization = auth
        var authError: NSError?
        guard auth.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            unlocking = false
            let alert = UIAlertController(title: "Защита архива", message: "Настройте код-пароль в настройках iPhone для доступа к архиву.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Закрыть", style: .default) { [weak self] _ in self?.close() })
            present(alert, animated: true)
            return
        }
        auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Открыть архив и настройки AvaGram") { [weak self] success, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.unlocking = false
                self.authorization = nil
                if success { self.unlocked() }
                else { self.close() }
            }
        }
    }

    private func unlocked() {
        authenticated = true
        rebuild()
        if let record = initialRecord {
            initialRecord = nil
            archive.lookup(record.key) { [weak self] current in
                guard let self, self.authenticated, self.navigationController?.topViewController === self else { return }
                guard let current else {
                    self.avaAlert("Копия недоступна", "Запись удалена из архива или закончился срок её хранения.")
                    return
                }
                let detail = AvaRecordDetail(archive: self.archive, record: current)
                self.navigationController?.pushViewController(detail, animated: false)
            }
        }
    }

    private var contact: AvaWire.Contact? { chat?.binding.flatMap { calls.contact(for: $0) } }

    @objc private func rebuild() {
        guard isViewLoaded else { return }
        guard authenticated else { sections = []; tableView.reloadData(); return }
        let options = archive.options
        var callRows: [Item] = []
        let callFooter: String
        if calls.localContact == nil {
            callRows = [.connect]
            callFooter = "Нужен одноразовый код для этого iPhone. У каждого устройства свой код."
        } else {
            callRows.append(.myLink)
            if calls.alertsAvailable && !calls.pushAvailable { callRows.append(.alerts) }
            if let chat, chat.binding != nil {
                if contact != nil {
                    callRows += [.voice, .video, .unpair]
                    callFooter = "Кнопка вызова в этом чате тоже использует AvaCall. Во время звонка сверьте восемь цифр с собеседником."
                } else {
                    callRows.append(.pair)
                    callFooter = "Обменяйтесь ссылками и добавьте друг друга. Только после этого можно позвонить."
                }
            } else {
                callFooter = "Удерживайте аватар в личной переписке, откройте AvaGram и добавьте ссылку собеседника."
            }
        }
        if chat == nil { callRows.append(.server) }
        let availability: String
        if calls.localContact == nil || calls.pushAvailable { availability = "" }
        else if calls.alertsEnabled { availability = " Если приложение закрыто, откройте его по уведомлению AvaCall." }
        else { availability = " Чтобы принимать звонки, держите приложение открытым или подключите уведомления." }
        var rows: [Item] = chat == nil ? [.archiveAll] : [.archive, .archiveAll]
        if chat != nil { rows += [.chat, .chatRules] }
        else { rows.append(.enabled) }
        rows += [.rules, .exceptions]
        if options.enabled { rows.append(.inline) }
        sections = [
            Section(title: "AvaCall · \(calls.localContact == nil ? "звонки" : calls.status)", footer: callFooter + availability, rows: callRows),
            Section(title: "На этом iPhone", footer: "Исключения действуют только для выбранного чата. Секретные чаты подключаются по одному.", rows: rows),
            Section(title: "Приватность", footer: "Настройки сохраняются отдельно для каждого аккаунта на этом устройстве.", rows: [.ghost, .privacy, .lock]),
            Section(title: "Хранилище", footer: "Архив зашифрован и исключён из резервной копии. До 20 000 сообщений и 20 версий каждого. Сохранённые вручную фото не входят в лимиты. Полная очистка удалит и их.", rows: [.lifetime, .capacity, .usage, .clear])
        ]
        switch AvaLiveRules.current[.sectionsOrder] {
        case 1: sections.swapAt(0, 1)
        case 2: sections.insert(sections.remove(at: 2), at: 0)
        default: break
        }
        if chat == nil {
            sections.append(Section(title: "Обновления", footer: "Меняются оформление и работа встроенных функций. Переписка и личные настройки остаются на iPhone.", rows: AvaLiveRules.current.groups.isEmpty ? [.updates] : [.catalog, .updates]))
        }
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].title }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { sections[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = sections[indexPath.section].rows[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        let options = archive.options
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        content.imageProperties.maximumSize = CGSize(width: 26, height: 26)
        content.imageProperties.reservedLayoutSize = CGSize(width: 28, height: 28)
        func set(_ title: String, _ icon: String, _ detail: String? = nil, toggle: Bool? = nil, destructive: Bool = false) {
            content.text = title
            content.secondaryText = detail
            content.image = UIImage(systemName: icon)
            content.imageProperties.tintColor = destructive ? .systemRed : .systemBlue
            if destructive { content.textProperties.color = .systemRed }
            if let toggle {
                let control = UISwitch()
                control.isOn = toggle
                control.accessibilityLabel = title
                control.addAction(UIAction { [weak self, weak control] _ in
                    guard let self, let control else { return }
                    self.toggle(item, value: control.isOn)
                }, for: .valueChanged)
                cell.accessoryView = control
                cell.selectionStyle = .none
            } else if !destructive { cell.accessoryType = .disclosureIndicator }
        }
        switch item {
        case .connect: set(loading ? "Подключение…" : "Подключить устройство", "key.fill", AvaWire.host)
        case .server: set("Сервер AvaCall", "network", AvaWire.host)
        case .catalog: set("Возможности AvaGram", "slider.horizontal.3", "Цитаты, оформление, загрузки и звонки")
        case .updates: set("Обновления AvaGram", "arrow.triangle.2.circlepath", AvaLiveUpdates.shared.status)
        case .alerts: set("Входящие при закрытом приложении", "bell.badge.fill", calls.alertsEnabled ? "Уведомления подключены" : "Через значок AvaCall на экране «Домой»")
        case .myLink: set("Скопировать мою ссылку", "link", calls.localContact?.id)
        case .pair: set("Добавить собеседника", "person.badge.plus")
        case .voice: set("Аудиозвонок", "phone.fill", contact?.id)
        case .video: set("Видеозвонок", "video.fill", contact?.id)
        case .unpair: set("Отвязать контакт", "person.crop.circle.badge.minus", destructive: true)
        case .archive: set("Архив чата", "archivebox.fill", "Удалённые сообщения и правки")
        case .archiveAll: set("Весь архив", "tray.full.fill", "Поиск по всем чатам аккаунта")
        case .enabled: set("Вести архив", "clock.arrow.circlepath", toggle: options.enabled)
        case .chat:
            if let chat { set("Сохранять этот чат", "bubble.left.fill", toggle: options.includes(chat.peer, kind: chat.kind)) }
        case .rules:
            let general = options.resolved(.account)
            let summary = options.download ? "Wi-Fi до \(AvaAdvancedSettings.size(general.limit(.wifi))) · сотовая до \(AvaAdvancedSettings.size(general.limit(.mobile)))" : "Автозагрузка выключена"
            set("Загрузки и архив", "arrow.down.circle.fill", options.enabled ? summary : "Архив выключен")
        case .chatRules: set("Правила чата", "slider.horizontal.3", "Форматы, сети и исключения")
        case .exceptions:
            let count = options.exceptionPeers.count
            set("Исключения", "person.crop.circle.badge.checkmark", count == 0 ? "Добавить чат" : "Чатов с особыми правилами · \(count)")
        case .inline: set("Показывать удалённые в чате", "trash.circle.fill", "Копии видны в переписке без отдельного запроса Face ID", toggle: options.showDeleted)
        case .lock: set("Запрашивать код или биометрию", "lock.fill", toggle: options.lock)
        case .privacy: set("Медиа и снимки", "camera.viewfinder", "Одноразовые фото, снимки экрана и скачивание")
        case .ghost: set("Режим призрака", "eye.slash.fill", options.privacy.ghost == true ? "Включён" : "Выключен")
        case .lifetime: set("Срок хранения", "calendar", options.days == 0 ? "Без ограничения по времени" : "\(options.days) дн.")
        case .capacity: set("Лимит вложений", "internaldrive.fill", Self.bytes(options.megabytes))
        case .usage: set(chat == nil ? "Место в архиве" : "Файлы чата", "chart.pie.fill", "Размер и выборочная очистка")
        case .clear: set(chat == nil ? "Очистить весь архив" : "Очистить архив этого чата", "trash", destructive: true)
        }
        cell.contentConfiguration = content
        return cell
    }

    private static func bytes(_ mb: Int) -> String { mb >= 1024 ? "\(mb / 1024) ГБ" : "\(mb) МБ" }

    private func toggle(_ item: Item, value: Bool) {
        var next = archive.options
        switch item {
        case .enabled: next.enabled = value
        case .chat: if let chat { next.setChat(chat.peer, kind: chat.kind, enabled: value) }
        case .inline: next.inlineDeleted = value
        case .lock: next.lock = value
        default: return
        }
        let commit = { [weak self] in
            guard let self else { return }
            self.archive.setOptions(next)
            self.onUpdate()
            self.rebuild()
        }
        let cancel = { [weak self] in self?.rebuild() }
        if item == .lock && !value {
            avaConfirm("Отключить проверку?", detail: "Любой, у кого есть доступ к разблокированному iPhone и приложению, сможет открыть архив.", button: "Отключить", destructive: true, cancelled: { cancel() }, action: commit)
        } else { commit() }
    }

    private func showUpdates() {
        let updates = AvaLiveUpdates.shared
        let store = AvaRuleStore.shared
        let rules = store.current
        var lines = [updates.status]
        if store.configured {
            if let result = updates.lastResult { lines.append(result) }
            if !rules.note.isEmpty { lines.append(rules.note) }
            if store.enabled {
                lines.append("Сервер " + AvaWire.host + ". Проверка при открытии и каждые " + String(rules[.refreshMinutes]) + " мин в приложении.")
                lines.append("Цитаты до " + String(rules[.quoteCharacters]) + " символов. Непрозрачность удалённых сообщений " + String(rules[.deletedOpacity]) + "%.")
            }
            lines.append("После отключения действуют встроенные значения. Архив и личные настройки не меняются.")
        } else {
            lines.append("В этой сборке нет открытого ключа обновлений. Действуют встроенные значения.")
        }
        let alert = UIAlertController(title: "Обновления AvaGram", message: lines.joined(separator: "\n\n"), preferredStyle: .alert)
        if store.configured {
            if store.enabled {
                alert.addAction(UIAlertAction(title: "Проверить сейчас", style: .default) { _ in updates.check(manual: true) })
            }
            let enabled = store.enabled
            alert.addAction(UIAlertAction(title: enabled ? "Вернуть встроенные" : "Включить обновления", style: .default) { _ in
                updates.setEnabled(!enabled)
            })
        }
        alert.addAction(UIAlertAction(title: "Закрыть", style: .cancel))
        (navigationController?.topViewController ?? self).present(alert, animated: true)
    }

    private func configureAlerts() {
        let instructions = "Откройте страницу в Safari и добавьте её на экран «Домой». Вернитесь сюда, скопируйте код и вставьте его в приложение со значка AvaCall. При звонке нажмите уведомление. Если iOS попросит подтверждение, выберите «Открыть AvaGram»."
        let alert = UIAlertController(title: "Входящие AvaCall", message: instructions, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Открыть страницу", style: .default) { _ in
            if let url = URL(string: AvaWire.base + "/ring/") { UIApplication.shared.open(url) }
        })
        alert.addAction(UIAlertAction(title: "Скопировать код на 15 минут", style: .default) { [weak self] _ in
            self?.changeAlerts(disable: false)
        })
        if calls.alertsEnabled {
            alert.addAction(UIAlertAction(title: "Отключить уведомления", style: .destructive) { [weak self] _ in
                self?.changeAlerts(disable: true)
            })
        }
        alert.addAction(UIAlertAction(title: "Закрыть", style: .cancel))
        present(alert, animated: true)
    }

    private func changeAlerts(disable: Bool) {
        calls.changeAlerts(disable: disable) { [weak self] success in
            guard let self, self.viewIfLoaded?.window != nil else { return }
            if !success {
                self.avaAlert("Сервис недоступен", "Проверьте соединение и повторите через несколько секунд.")
            } else if disable {
                self.avaAlert("Уведомления отключены", "Когда приложение открыто, звонки продолжат поступать.")
            } else {
                self.avaAlert("Код скопирован", "Откройте AvaCall с экрана «Домой». Вставьте код в течение 15 минут и разрешите уведомления. Не передавайте код другим людям.")
            }
        }
    }

    private func prompt(enrolling: Bool) {
        guard !loading else { return }
        let alert = UIAlertController(title: enrolling ? "Подключить AvaCall" : "Добавить собеседника",
                                      message: enrolling ? "Вставьте код приглашения для этого iPhone. Он действует один раз." : "Вставьте личную ссылку, полученную от собеседника по проверенному каналу.",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = enrolling ? "Код приглашения" : "Ссылка на контакт"
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.smartDashesType = .no
            field.smartQuotesType = .no
            field.keyboardType = .asciiCapable
            field.isSecureTextEntry = enrolling
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        alert.addAction(UIAlertAction(title: enrolling ? "Подключить" : "Проверить", style: .default) { [weak self, weak alert] _ in
            guard let self, let text = alert?.textFields?.first?.text else { return }
            if enrolling {
                self.loading = true
                self.rebuild()
                self.calls.enroll(text) { [weak self] result in
                    guard let self else { return }
                    self.loading = false
                    self.rebuild()
                    if case let .failure(error) = result { self.showFailure(error) }
                }
            } else {
                guard let contact = AvaWire.Contact(link: text), let binding = self.chat?.binding, contact.id != self.calls.localContact?.id else {
                    self.showFailure(AvaCallClient.ConnectionError.invalid)
                    return
                }
                self.avaConfirm("Привязать \(contact.id)?", detail: "Сверьте с собеседником начало и конец ключа\n\(contact.key.prefix(8))…\(contact.key.suffix(8))\n\nКнопка вызова в этом чате будет использовать AvaCall.", button: "Привязать") { [weak self] in
                    guard let self else { return }
                    do { try self.calls.pair(contact, binding: binding); self.rebuild() }
                    catch { self.showFailure(error) }
                }
            }
        })
        present(alert, animated: true)
    }

    private func showFailure(_ error: Error) {
        avaAlert("AvaCall", (error as? AvaCallClient.ConnectionError)?.errorDescription
                 ?? (error as? AvaCallTransport.Failure)?.errorDescription ?? "Не удалось записать данные в Связку ключей iPhone.")
    }

    private func choose(_ item: Item, source: UIView?) {
        let duration = item == .lifetime
        let sheet = UIAlertController(title: duration ? "Срок хранения" : "Лимит вложений", message: "Если уменьшить лимит, самые старые записи будут удалены.", preferredStyle: .actionSheet)
        let choices = duration ? [7, 30, 90, 365, 0] : [256, 512, 1024, 2048, 4096, 8192, 16384, 32768]
        for choice in choices {
            let title = duration ? (choice == 0 ? "Без ограничения по времени" : "\(choice) дн.") : Self.bytes(choice)
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                guard let self else { return }
                var options = self.archive.options
                if duration { options.days = choice } else { options.megabytes = choice }
                self.archive.setOptions(options)
                self.rebuild()
            })
        }
        sheet.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        sheet.popoverPresentationController?.sourceView = source ?? view
        sheet.popoverPresentationController?.sourceRect = source?.bounds ?? view.bounds
        present(sheet, animated: true)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard authenticated else { return }
        let item = sections[indexPath.section].rows[indexPath.row]
        performItem(item, source: tableView.cellForRow(at: indexPath))
    }

    private func performItem(_ item: Item, source: UIView?) {
        guard authenticated else { return }
        switch item {
        case .catalog:
            let controller = AvaLiveMenu { [weak self] action in
                let targets: [String: Item] = ["archive": .archiveAll, "downloads": .rules, "exceptions": .exceptions,
                    "storage": .usage, "privacy": .privacy, "ghost": .ghost, "server": .server, "updates": .updates]
                if let target = targets[action] { self?.performItem(target, source: nil) }
            }
            navigationController?.pushViewController(controller, animated: true)
        case .connect: prompt(enrolling: true)
        case .server: navigationController?.pushViewController(AvaCallServerController(), animated: true)
        case .updates: showUpdates()
        case .alerts: configureAlerts()
        case .myLink:
            if let contact = calls.localContact {
                UIPasteboard.general.setItems([["public.utf8-plain-text": contact.link]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                avaAlert("Ссылка скопирована", "Отправьте её собеседнику. В ссылке только ваш идентификатор и открытый ключ.")
            }
        case .pair: prompt(enrolling: false)
        case .voice, .video:
            if let binding = chat?.binding { calls.callIfPaired(binding: binding, video: item == .video) }
        case .unpair:
            if let binding = chat?.binding {
                avaConfirm("Отвязать контакт?", detail: "Стандартная кнопка вызова снова будет использовать звонки Telegram.", button: "Отвязать", destructive: true) { [weak self] in
                    guard let self else { return }
                    do { try self.calls.pair(nil, binding: binding); self.rebuild() }
                    catch { self.showFailure(error) }
                }
            }
        case .archive, .archiveAll:
            let list = AvaRecordList(archive: archive, peer: item == .archive ? chat?.peer : nil)
            navigationController?.pushViewController(list, animated: true)
        case .rules, .chatRules, .exceptions, .privacy, .ghost:
            let page: AvaAdvancedSettings.Page
            switch item {
            case .chatRules:
                guard let chat else { return }
                page = .rules(.chat(chat.peer, chat.kind))
            case .exceptions: page = .exceptions
            case .privacy: page = .privacy
            case .ghost: page = .ghost
            default: page = .rules(.account)
            }
            let controller = AvaAdvancedSettings(archive: archive, page: page, chatName: item == .chatRules ? chat?.name : nil, onUpdate: { [weak self] in
                self?.rebuild()
                self?.onUpdate()
            })
            navigationController?.pushViewController(controller, animated: true)
        case .capacity, .lifetime: choose(item, source: source)
        case .usage:
            navigationController?.pushViewController(AvaStorageController(archive: archive, peer: chat?.peer), animated: true)
        case .clear:
            avaConfirm(chat == nil ? "Очистить весь архив?" : "Удалить архив чата?", detail: "Локальные копии сообщений и файлов будут удалены без возможности отмены. Переписка в Telegram останется на месте.", button: "Очистить", destructive: true) { [weak self] in
                guard let self else { return }
                self.archive.clear(peer: self.chat?.peer) { [weak self] result in
                    switch result {
                    case .success: self?.avaAlert("Архив очищен", "Чтобы новые копии не появлялись, отключите сохранение в настройках архива.")
                    case .failure: self?.avaAlert("Не удалось очистить архив", "Разблокируйте устройство и попробуйте ещё раз.")
                    }
                }
            }
        default: break
        }
    }
}
