import Foundation
import UIKit
#if canImport(TelegramCore)
import TelegramCore
#endif

private extension AvaLiveRules.Key {
    var label: String {
        switch self {
        case .quoteCharacters: return "Длина цитаты"
        case .quoteAuthorCharacters: return "Длина имени"
        case .quoteAuthorStyle: return "Автор цитаты"
        case .quoteCollapsed: return "Свернуть цитату"
        case .quoteMediaIcons: return "Значки вложений"
        case .quoteDivider: return "Разделитель после имени"
        case .deletedOpacity: return "Непрозрачность удалённых"
        case .deletedSeparator: return "Разделитель перед временем"
        case .archiveBefore: return "Текст перед совпадением"
        case .archiveAfter: return "Текст после совпадения"
        case .backgroundDownloads: return "Фоновые загрузки"
        case .downloadQueue: return "Длина очереди"
        case .downloadTimeout: return "Ожидание файла"
        case .archiveRefreshMillis: return "Обновление архива"
        case .reconnectCapSeconds: return "Пауза до подключения"
        case .ringbackPauseMillis: return "Пауза между гудками"
        case .ringbackTone: return "Гудки при вызове"
        case .callAlertSeconds: return "Ожидание ответа"
        case .sectionsOrder: return "Первый раздел"
        case .refreshMinutes: return "Проверка обновлений"
        }
    }

    func display(_ value: Int) -> String {
        switch self {
        case .quoteAuthorStyle: return ["Без имени", "Имя", "Имя со ссылкой"][value]
        case .quoteCollapsed, .quoteMediaIcons: return value == 0 ? "Нет" : "Да"
        case .quoteDivider: return ["Двоеточие", "Точка", "Тире"][value]
        case .deletedOpacity: return String(value) + "%"
        case .deletedSeparator: return ["Точка", "Пробел", "Черта"][value]
        case .archiveRefreshMillis, .ringbackPauseMillis: return String(value) + " мс"
        case .downloadTimeout, .reconnectCapSeconds, .callAlertSeconds: return String(value) + " с"
        case .ringbackTone: return ["Обычные", "Ниже", "Выше"][value]
        case .sectionsOrder: return ["AvaCall", "Архив", "Приватность"][value]
        case .refreshMinutes: return String(value) + " мин"
        default: return String(value)
        }
    }
}

/// A server-defined selection of native screens, guides, choices and presets.
/// Only the local, fixed routing table below can open an existing screen.
final class AvaLiveMenu: UITableViewController {
    private let store: AvaRuleStore
    private var snapshot: AvaLiveRules
    private let open: (String) -> Void

    init(store: AvaRuleStore = .shared, open: @escaping (String) -> Void) {
        self.store = store
        self.snapshot = store.current
        self.open = open
        super.init(style: .insetGrouped)
        title = "Возможности"
    }
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.estimatedRowHeight = 62
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: AvaLiveUpdates.changed, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    @objc private func reload() {
        snapshot = store.current
        if store.localChoices.isEmpty || snapshot.revision == 0 {
            navigationItem.rightBarButtonItem = nil
        } else if navigationItem.rightBarButtonItem == nil {
            let button = UIBarButtonItem(image: UIImage(systemName: "arrow.counterclockwise"), style: .plain, target: self, action: #selector(reset))
            button.accessibilityLabel = "Сбросить мой выбор"
            navigationItem.rightBarButtonItem = button
        }
        tableView.backgroundView = nil
        if snapshot.groups.isEmpty {
            let label = UILabel()
            label.numberOfLines = 0
            label.text = "Действуют встроенные настройки."
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            tableView.backgroundView = label
        }
        tableView.reloadData()
    }

    @objc private func reset() {
        let version = snapshot.revision
        avaConfirm("Сбросить выбор?", detail: "Для этого iPhone снова будут действовать значения из обновлений AvaGram. Личные правила чатов не изменятся.", button: "Сбросить") { [weak self] in
            guard let self else { return }
            self.apply([:], resetting: Set(self.store.localChoices.keys), version: version)
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { snapshot.groups.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { snapshot.groups[section].items.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { snapshot.groups[section].title }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { snapshot.groups[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let entry = snapshot.groups[indexPath.section].items[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        content.imageProperties.tintColor = .systemBlue
        content.imageProperties.maximumSize = CGSize(width: 24, height: 24)
        content.imageProperties.reservedLayoutSize = CGSize(width: 26, height: 26)
        content.text = entry.title
        content.secondaryText = entry.detail.isEmpty ? nil : entry.detail
        cell.accessoryType = .disclosureIndicator
        switch entry.action {
        case "control":
            if let key = entry.field {
                content.image = UIImage(systemName: "slider.horizontal.3")
                let selected = store.localChoices[key] == nil ? "" : " · Мой выбор"
                content.secondaryText = key.display(snapshot[key]) + selected
            }
        case "preset":
            content.image = UIImage(systemName: "square.stack.3d.up")
            let choices = store.localChoices
            if entry.preset.allSatisfy({ choices[$0.key] == $0.value }) { cell.accessoryType = .checkmark }
        case "guide":
            content.secondaryText = "Как это работает"
            content.image = UIImage(systemName: "questionmark.circle")
        default:
            let icons = ["archive": "archivebox", "downloads": "arrow.down.circle", "exceptions": "line.3.horizontal.decrease.circle",
                         "privacy": "lock", "ghost": "eye.slash", "storage": "internaldrive", "server": "network", "updates": "arrow.triangle.2.circlepath"]
            content.image = UIImage(systemName: icons[entry.action] ?? "arrow.up.right")
        }
        cell.contentConfiguration = content
        return cell
    }

    private func apply(_ values: [AvaLiveRules.Key: Int], resetting: Set<AvaLiveRules.Key> = [], version: Int) {
        guard store.choose(values, resetting: resetting, revision: version) else {
            reload()
            avaAlert("Настройки изменились", "Откройте пункт ещё раз, чтобы подтвердить актуальный вариант.")
            return
        }
        NotificationCenter.default.post(name: AvaLiveUpdates.changed, object: nil)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard snapshot.revision == store.current.revision else { reload(); return }
        let entry = snapshot.groups[indexPath.section].items[indexPath.row]
        let version = snapshot.revision
        switch entry.action {
        case "guide": avaAlert(entry.title, entry.detail)
        case "preset":
            let changes = entry.preset.sorted { $0.key.rawValue < $1.key.rawValue }.map { $0.key.label + " · " + $0.key.display($0.value) }
            avaConfirm(entry.title, detail: changes.joined(separator: "\n") + "\n\nВаш выбор сохранится на этом iPhone при следующих обновлениях.", button: "Применить") { [weak self] in
                self?.apply(entry.preset, version: version)
            }
        case "control":
            guard let key = entry.field, let choices = entry.choices else { return }
            let sheet = UIAlertController(title: key.label, message: entry.detail.isEmpty ? nil : entry.detail, preferredStyle: .actionSheet)
            for value in choices {
                let name = key.display(value) + (value == snapshot[key] ? "  ✓" : "")
                sheet.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in self?.apply([key: value], version: version) })
            }
            if store.localChoices[key] != nil {
                sheet.addAction(UIAlertAction(title: "Как в обновлении", style: .default) { [weak self] _ in
                    self?.apply([:], resetting: [key], version: version)
                })
            }
            sheet.addAction(UIAlertAction(title: "Отмена", style: .cancel))
            let source = tableView.cellForRow(at: indexPath)
            sheet.popoverPresentationController?.sourceView = source ?? view
            sheet.popoverPresentationController?.sourceRect = source?.bounds ?? view.bounds
            present(sheet, animated: true)
        case "archive", "downloads", "exceptions", "storage", "privacy", "ghost", "server", "updates":
            open(entry.action)
        default: break
        }
    }
}
