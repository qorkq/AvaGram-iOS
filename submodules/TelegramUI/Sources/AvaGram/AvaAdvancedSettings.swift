import Foundation
import UIKit
#if canImport(TelegramCore)
import TelegramCore
#endif

private extension AvaChatKind {
    var label: String {
        switch self {
        case .personal: return "Личные чаты"
        case .group: return "Группы и темы"
        case .channel: return "Каналы"
        case .secret: return "Секретные чаты"
        case .unavailable: return "Чат"
        }
    }

    var symbol: String {
        switch self {
        case .personal: return "person.fill"
        case .group: return "person.3.fill"
        case .channel: return "megaphone.fill"
        case .secret: return "lock.fill"
        case .unavailable: return "bubble.left.fill"
        }
    }
}

private extension AvaMediaKind {
    var presentation: (String, String) {
        switch self {
        case .photo: return ("Фотографии", "photo")
        case .video: return ("Видео", "video.fill")
        case .voice: return ("Голосовые", "waveform")
        case .roundVideo: return ("Видеосообщения", "video.circle.fill")
        case .audio: return ("Музыка и аудио", "music.note")
        case .animation: return ("GIF и анимации", "play.rectangle.fill")
        case .sticker: return ("Стикеры", "face.smiling")
        case .document: return ("Документы и другие файлы", "doc.fill")
        }
    }
}

private extension AvaTransfer {
    var label: String {
        switch self {
        case .archive: return "Хранить в архиве"
        case .wifi: return "По Wi-Fi"
        case .mobile: return "По сотовой сети"
        }
    }
    var symbol: String {
        switch self {
        case .archive: return "archivebox.fill"
        case .wifi: return "wifi"
        case .mobile: return "antenna.radiowaves.left.and.right"
        }
    }
}

/// Each page resolves its own values on appearance. Editing a single field in
/// a chat never freezes the rest of the parent's settings for that chat.
final class AvaAdvancedSettings: UITableViewController {
    enum Page {
        case rules(AvaRuleScope)
        case types(AvaRuleScope, AvaTransfer)
        case privacy, ghost, exceptions
    }
    private enum Switch {
        case personal, groups, channels, enabled, download, edits, text, feed, page, once, hold, fetchOnce
        case secret, silent, protectedShots, protectedFiles, protectedArchive, export
        case ghost, online, stories, typing, media(AvaMediaKind)
    }
    private enum Action {
        case open(Page), toggle(Switch, Bool), limit(AvaTransfer), age, chat
        case types(Bool), inheritTypes, reset
    }
    private struct Row {
        let title: String
        let image: String
        let detail: String?
        let action: Action
        init(_ title: String, _ image: String, _ detail: String? = nil, _ action: Action) {
            self.title = title
            self.image = image
            self.detail = detail
            self.action = action
        }
    }
    private struct Group {
        let title: String?
        let detail: String?
        let rows: [Row]
        init(_ title: String?, _ detail: String?, _ rows: [Row]) {
            self.title = title
            self.detail = detail
            self.rows = rows
        }
    }
    private struct Peer {
        let id: Int64
        let name: String
        let kind: AvaChatKind
    }

    private let archive: AvaArchiveAccess
    private let page: Page
    private let onUpdate: () -> Void
    private let chatName: String?
    private var groups: [Group] = []
    private var peers: [Int64: Peer] = [:]
    private var lookupFailed = false
    private var searchText = ""

    init(archive: AvaArchiveAccess, page: Page, chatName: String? = nil, onUpdate: @escaping () -> Void) {
        self.archive = archive
        self.page = page
        self.chatName = chatName
        self.onUpdate = onUpdate
        super.init(style: .insetGrouped)
        navigationItem.largeTitleDisplayMode = .never
    }
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.estimatedRowHeight = 58
        if case .exceptions = page {
            let search = UISearchController(searchResultsController: nil)
            search.obscuresBackgroundDuringPresentation = false
            search.searchBar.placeholder = "Название чата или ID"
            search.searchResultsUpdater = self
            navigationItem.searchController = search
            navigationItem.hidesSearchBarWhenScrolling = false
            definesPresentationContext = true
            archive.list(peer: nil) { [weak self] result in
                guard let self else { return }
                if case let .success(records) = result {
                    for row in records where self.peers[row.key.peer] == nil {
                        self.peers[row.key.peer] = Peer(id: row.key.peer, name: row.chat,
                                                      kind: row.chatKind ?? self.archive.options.exceptionKinds?[row.key.peer] ?? .unavailable)
                    }
                } else { self.lookupFailed = true }
                self.rebuild()
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        rebuild()
    }

    private var scope: AvaRuleScope {
        switch page {
        case let .rules(value), let .types(value, _): return value
        default: return .account
        }
    }

    static func size(_ value: Int) -> String {
        value >= 1024 && value % 1024 == 0 ? "\(value / 1024) ГБ" : "\(value) МБ"
    }

    private func ageText(_ value: Int) -> String {
        value == 0 ? "Без ограничения" : value == 1 ? "Последние 24 часа" : "\(value) дн."
    }

    private func rebuild() {
        let prefs = archive.options
        let privacy = prefs.privacy
        let rule = prefs.resolved(scope)
        let custom = prefs.override(for: scope)
        var contents: [Group] = []
        switch page {
        case .rules:
            var general: [Row] = []
            switch scope {
            case .account:
                title = "Загрузки и архив"
                general = [
                    Row("Вести архив", "archivebox.fill", nil, .toggle(.enabled, prefs.enabled)),
                    Row("Автозагрузка", "arrow.down.circle.fill", "Фоновая загрузка для архива", .toggle(.download, prefs.download))
                ]
            case let .source(source):
                title = source.label
                switch source {
                case .personal: general = [Row("Сохранять личные чаты", source.symbol, nil, .toggle(.personal, prefs.includePersonal))]
                case .group: general = [Row("Сохранять группы", source.symbol, nil, .toggle(.groups, prefs.includeGroups))]
                case .channel: general = [Row("Сохранять каналы", source.symbol, nil, .toggle(.channels, prefs.includeChannels))]
                case .secret, .unavailable: break
                }
            case let .chat(id, _):
                title = "Правила чата"
                let value = prefs.chats[id].map { $0 ? "Сохранять" : "Исключить" } ?? "По общим правилам"
                general = [Row(chatName ?? "Этот чат", "bubble.left.and.bubble.right.fill", value, .chat)]
            }
            if !general.isEmpty {
                contents.append(Group(nil, prefs.enabled ? nil : "Архив аккаунта выключен. Правила сохранятся на будущее.", general))
            }
            func media(_ destination: AvaTransfer) -> Row {
                let count = rule.types(destination).count
                var detail = count == 0 ? "Ничего" : count == AvaMediaKind.allCases.count ? "Все форматы" : "\(count) из \(AvaMediaKind.allCases.count)"
                if destination != .archive && count != 0 { detail += " · до \(Self.size(rule.limit(destination)))" }
                if scope != .account && custom[destination] == nil { detail += " · по умолчанию" }
                return Row(destination.label, destination.symbol, detail, .open(.types(scope, destination)))
            }
            contents.append(Group("Содержимое", "Вложения, уже полученные Telegram, сохраняются по правилам архива. Ручной экспорт работает отдельно.", [
                Row("Текст и подписи", "text.alignleft", nil, .toggle(.text, rule.saveText != false)),
                Row("История правок", "clock.arrow.circlepath", nil, .toggle(.edits, rule.keepRevisions != false)),
                media(.archive)
            ]))
            var networkRows = [media(.wifi), media(.mobile), Row("Возраст сообщений", "calendar", ageText(rule.ageDays ?? 1), .age)]
            if scope != .account {
                networkRows.append(Row("При получении", "tray.and.arrow.down.fill", "Даже в непрочитанном чате", .toggle(.feed, rule.fetchUnopened == true)))
                networkRows.append(Row("При открытии чата", "eye.fill", "В том числе при прокрутке", .toggle(.page, rule.fetchOnOpen == true)))
            }
            contents.append(Group("Автозагрузка", prefs.download ?
                "Загружаются только выбранные для архива форматы. Лимит применяется к одному файлу. Настройки загрузок самого Telegram не меняются." :
                "Автозагрузка для всего аккаунта выключена. Уже полученные файлы можно хранить и экспортировать.", networkRows))
            if scope == .account {
                var sources: [Row] = []
                for source in [AvaChatKind.personal, .group, .channel, .secret] {
                    let custom = prefs.override(for: .source(source)) != AvaMediaRule()
                    let state = source == .secret ? "Подключаются по одному" : custom ? "Свои правила" : "Общие правила"
                    sources.append(Row(source.label, source.symbol, state, .open(.rules(.source(source)))))
                }
                sources.append(Row("Исключения", "slider.horizontal.3", "\(prefs.exceptionPeers.count) чатов", .open(.exceptions)))
                contents.append(Group("По типу чата", "Сначала применяются настройки аккаунта, затем тип чата и в последнюю очередь исключения.", sources))
            }
            let overridden = custom != AvaMediaRule() || {
                if case let .chat(id, _) = scope { return prefs.chats[id] != nil }
                return false
            }()
            if overridden {
                contents.append(Group(nil, "Старые копии останутся в архиве.", [
                    Row(scope == .account ? "Сбросить общие правила" : "Вернуть общие правила", "arrow.counterclockwise", nil, .reset)
                ]))
            }
        case let .types(_, destination):
            title = destination.label
            let selected = rule.types(destination)
            var shortcuts = [Row("Выбрать всё", "checkmark.circle", nil, .types(true)),
                             Row("Отключить всё", "minus.circle", nil, .types(false))]
            if scope != .account && (custom[destination] != nil || (destination == .wifi && custom.wifiMB != nil) || (destination == .mobile && custom.mobileMB != nil)) {
                shortcuts.append(Row("Как в общих правилах", "arrow.counterclockwise", nil, .inheritTypes))
            }
            contents.append(Group(nil, nil, shortcuts))
            let formats = AvaMediaKind.allCases.map { kind -> Row in
                let (name, image) = kind.presentation
                let hint = destination != .archive && !rule.keeps(kind) ? "Отключено в «Хранить в архиве»" : nil
                return Row(name, image, hint, .toggle(.media(kind), selected.contains(kind.rawValue)))
            }
            contents.append(Group("Форматы", destination == .archive ? "Одноразовые медиа настраиваются отдельно в разделе приватности." : nil, formats))
            if destination != .archive {
                contents.append(Group("Размер файла", "Для файла всегда нужен свободный объём в хранилище iPhone. Файлы больше лимита архива можно сохранять вручную.", [
                    Row("До", "internaldrive", Self.size(rule.limit(destination)), .limit(destination))
                ]))
            }
        case .privacy:
            title = "Медиа и снимки"
            var once = [Row("Сохранять одноразовые", "1.circle.fill", "На этом iPhone, в личном архиве", .toggle(.once, prefs.allowViewOnce))]
            if prefs.allowViewOnce {
                once.append(Row("Сжигать фото вручную", "flame.fill", "Только «Сжечь» отправляет отметку об открытии", .toggle(.hold, privacy.manualBurn != false)))
                if privacy.manualBurn != false {
                    once.append(Row("Загружать до открытия", "arrow.down.to.line", "По правилам автозагрузки фото", .toggle(.fetchOnce, privacy.fetchOncePhotos == true)))
                }
            }
            contents.append(Group("Одноразовые медиа", "Включите архив для чата. Удерживайте фото, чтобы скачать его до просмотра. В ручном режиме копия остаётся доступной после «Сжечь» и хранится до удаления вручную. Если оригинал уже исчез до загрузки, восстановить его нельзя.", once))
            var shots = [Row("Снимки в секретных чатах", "camera.viewfinder", nil, .toggle(.secret, prefs.allowSecretScreenshots))]
            if prefs.allowSecretScreenshots {
                shots.append(Row("Без уведомления о снимке", "bell.slash.fill", "Только снимки экрана на этом iPhone", .toggle(.silent, prefs.hideSecretShotNotice)))
            }
            contents.append(Group("Секретные чаты", "Запись экрана обрабатывается отдельно. Для архива секретный чат нужно подключить в его собственных настройках.", shots))
            contents.append(Group("Ручное сохранение", "Удерживайте фото, видео, голосовое или файл в переписке. Ручная загрузка может использовать сотовую сеть.", [
                Row("Меню «Скачать»", "arrow.down.to.line", "Сохранение в «Фото», «Файлы» или отправка копии", .toggle(.export, privacy.manualExports != false))
            ]))
            contents.append(Group("Когда копирование запрещено", "Только для доступных вам материалов с разрешения отправителя. Платный контент и служебные коды исключены.", [
                Row("Снимки экрана", "camera.fill", nil, .toggle(.protectedShots, privacy.protectedScreenshots == true)),
                Row("Скачивание вручную", "square.and.arrow.down.fill", nil, .toggle(.protectedFiles, privacy.protectedFiles == true)),
                Row("Копии в архиве", "archivebox.fill", nil, .toggle(.protectedArchive, privacy.protectedArchive == true))
            ]))
        case .ghost:
            title = "Режим призрака"
            contents.append(Group(nil, "Действует для этого аккаунта на этом устройстве. Статус могут выдать другой сеанс, отправка и чтение личных сообщений или реакция на историю.", [
                Row("Режим призрака", "eye.slash.fill", privacy.ghost == true ? "Включён" : "Выключен", .toggle(.ghost, privacy.ghost == true))
            ]))
            contents.append(Group("Пока режим включён", "Истории останутся непросмотренными. После выключения режима новый просмотр может отметить предыдущие истории того же автора. Уже отправленные отметки сохранятся.", [
                Row("Скрывать «в сети»", "person.crop.circle.badge.minus", "Не отправлять периодический статус", .toggle(.online, privacy.online != false)),
                Row("Скрывать просмотры историй", "circle.dashed", "В том числе закреплённых", .toggle(.stories, privacy.stories != false)),
                Row("Скрывать набор текста", "ellipsis.bubble.fill", "Включая запись голоса и загрузку", .toggle(.typing, privacy.typing != false))
            ]))
        case .exceptions:
            title = "Исключения"
            let ids = prefs.exceptionPeers
            func chatRow(_ value: Peer) -> Row {
                let status = prefs.chats[value.id].map { $0 ? "Сохранять" : "Исключён" } ?? (ids.contains(value.id) ? "Свои правила" : value.kind.label)
                return Row(value.name, value.kind.symbol, status, .open(.rules(.chat(value.id, value.kind))))
            }
            let matches: (Peer) -> Bool = { [searchText] value in
                searchText.isEmpty || value.name.localizedCaseInsensitiveContains(searchText) || String(value.id).contains(searchText)
            }
            let sorted: (Peer, Peer) -> Bool = { lhs, rhs in
                if lhs.name == rhs.name { return lhs.id < rhs.id }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            let exceptions = ids.map { id in
                peers[id] ?? Peer(id: id, name: "Чат \(id)", kind: prefs.exceptionKinds?[id] ?? .unavailable)
            }.filter(matches).sorted(by: sorted).map(chatRow)
            let choices = peers.values.filter { !ids.contains($0.id) && matches($0) }.sorted(by: sorted).map(chatRow)
            let noExceptions = searchText.isEmpty ? "Исключений пока нет." : "Нет подходящих исключений."
            contents.append(Group("Особые правила", exceptions.isEmpty ? noExceptions : "Откройте чат и выберите «Вернуть общие правила», чтобы снять исключение.", exceptions))
            contents.append(Group("Добавить из архива", lookupFailed ? "Не удалось открыть список. Разблокируйте устройство и попробуйте ещё раз." :
                "Если чата ещё нет в архиве, удерживайте его аватар в переписке и выберите AvaGram → Правила чата.", choices))
        }
        groups = contents
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { groups.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { groups[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { groups[section].title }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { groups[section].detail }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = groups[indexPath.section].rows[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "rule") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "rule")
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        content.secondaryText = row.detail
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        content.imageProperties.maximumSize = CGSize(width: 24, height: 24)
        content.imageProperties.reservedLayoutSize = CGSize(width: 28, height: 28)
        content.image = UIImage(systemName: row.image)
        content.imageProperties.tintColor = .systemBlue
        switch row.action {
        case let .toggle(key, value):
            let control = UISwitch()
            control.isOn = value
            control.accessibilityLabel = row.title
            control.accessibilityHint = row.detail
            control.addAction(UIAction { [weak self, weak control] _ in
                if let control { self?.change(key, to: control.isOn) }
            }, for: .valueChanged)
            cell.accessoryView = control
            cell.selectionStyle = .none
        case .reset, .inheritTypes, .types:
            content.textProperties.color = .systemBlue
        default: cell.accessoryType = .disclosureIndicator
        }
        cell.contentConfiguration = content
        return cell
    }

    private func update(_ change: (inout AvaArchiveOptions) -> Void) {
        var next = archive.options
        change(&next)
        archive.setOptions(next)
        onUpdate()
        rebuild()
    }

    private func change(_ key: Switch, to value: Bool) {
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            self.update { options in
                var rule = options.override(for: self.scope)
                switch key {
                case .enabled: options.enabled = value
                case .personal: options.personal = value
                case .groups: options.groups = value
                case .channels: options.channels = value
                case .download: options.download = value
                case .text: rule.saveText = value
                case .edits: rule.keepRevisions = value
                case .feed: rule.fetchUnopened = value
                case .page: rule.fetchOnOpen = value
                case .once:
                    options.allowViewOnce = value
                    options.viewOnceChoiceMade = true
                    if value && options.privacy.manualBurn == nil { options.privacy.manualBurn = true }
                case .hold: options.privacy.manualBurn = value
                case .fetchOnce: options.privacy.fetchOncePhotos = value
                case .secret:
                    options.allowSecretScreenshots = value
                    if !value { options.privacy.hiddenSecretShots = false }
                case .silent: options.privacy.hiddenSecretShots = value
                case .protectedShots: options.privacy.protectedScreenshots = value
                case .protectedFiles: options.privacy.protectedFiles = value
                case .protectedArchive: options.privacy.protectedArchive = value
                case .export: options.privacy.manualExports = value
                case .ghost: options.privacy.ghost = value
                case .online: options.privacy.online = value
                case .stories: options.privacy.stories = value
                case .typing: options.privacy.typing = value
                case let .media(kind):
                    guard case let .types(scope, destination) = self.page else { return }
                    var set = options.resolved(scope).types(destination)
                    if value { set.insert(kind.rawValue) } else { set.remove(kind.rawValue) }
                    rule[destination] = set
                }
                options.setRule(rule, for: self.scope)
            }
        }
        let warn: String?
        switch key {
        case .ghost:
            warn = "Изменение статуса и индикатора набора нарушает пункт 1.4 правил Telegram API. Доступ к приложению могут ограничить. Полная невидимость не гарантируется."
        case .once, .hold, .fetchOnce, .silent, .protectedShots, .protectedFiles, .protectedArchive:
            warn = "Согласуйте это с собеседником. Обход ограничений может нарушить правила Telegram API и привести к ограничению доступа."
        case .secret:
            warn = "Снимки могут сохраняться за пределами приложения. Без отдельной настройки собеседнику поступит уведомление."
        default: warn = nil
        }
        if value, let warn {
            avaConfirm("Включить функцию?", detail: warn, button: "Включить", cancelled: { [weak self] in self?.rebuild() }, action: apply)
        } else { apply() }
    }

    private func choose(_ title: String, source: UIView?, choices: [(String, Int)], selected: @escaping (Int) -> Void) {
        let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        for (label, value) in choices {
            sheet.addAction(UIAlertAction(title: label, style: .default) { _ in selected(value) })
        }
        sheet.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        sheet.popoverPresentationController?.sourceView = source ?? view
        sheet.popoverPresentationController?.sourceRect = source?.bounds ?? view.bounds
        present(sheet, animated: true)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = groups[indexPath.section].rows[indexPath.row]
        let source = tableView.cellForRow(at: indexPath)
        let target = scope
        switch row.action {
        case let .open(page):
            let name: String?
            if case let .rules(.chat(id, _)) = page { name = peers[id]?.name ?? row.title }
            else { name = chatName }
            let screen = AvaAdvancedSettings(archive: archive, page: page, chatName: name, onUpdate: onUpdate)
            navigationController?.pushViewController(screen, animated: true)
        case .toggle: break
        case .chat:
            guard case let .chat(peer, kind) = target else { return }
            choose(chatName ?? "Этот чат", source: source, choices: [("По общим правилам", 0), ("Сохранять", 1), ("Исключить", 2)]) { [weak self] value in
                self?.update { $0.setChat(peer, kind: kind, enabled: value == 0 ? nil : value == 1) }
            }
        case .reset:
            avaConfirm("Вернуть общие правила?", detail: "Настройки этого раздела будут сброшены. Сохранённые файлы останутся на месте.", button: "Сбросить") { [weak self] in
                self?.update {
                    if case let .chat(id, _) = target { $0.resetChat(id) }
                    else { $0.setRule(AvaMediaRule(), for: target) }
                }
            }
        case let .types(all):
            guard case let .types(_, destination) = page else { return }
            update { prefs in
                var rule = prefs.override(for: target)
                rule[destination] = all ? AvaMediaKind.all : []
                prefs.setRule(rule, for: target)
            }
        case .inheritTypes:
            guard case let .types(_, destination) = page else { return }
            update { prefs in
                var rule = prefs.override(for: target)
                rule[destination] = nil
                if destination == .wifi { rule.wifiMB = nil }
                if destination == .mobile { rule.mobileMB = nil }
                prefs.setRule(rule, for: target)
            }
        case let .limit(destination):
            let sizes = [1, 5, 10, 25, 50, 100, 256, 512, 1024, 2048, 4096]
            choose("Максимум на файл", source: source, choices: sizes.map { (Self.size($0), $0) }) { [weak self] choice in
                self?.update { prefs in
                    var rule = prefs.override(for: target)
                    if destination == .wifi { rule.wifiMB = choice } else { rule.mobileMB = choice }
                    prefs.setRule(rule, for: target)
                }
            }
        case .age:
            let days = [1, 3, 7, 30, 90, 365, 0]
            choose("Возраст сообщений", source: source, choices: days.map { (ageText($0), $0) }) { [weak self] choice in
                self?.update { prefs in
                    var rule = prefs.override(for: target)
                    rule.ageDays = choice
                    prefs.setRule(rule, for: target)
                }
            }
        }
    }
}

extension AvaAdvancedSettings: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        searchText = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        rebuild()
    }
}
