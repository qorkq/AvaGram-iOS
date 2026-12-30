import Foundation
import UIKit
#if canImport(TelegramCore)
import TelegramCore
#endif

/// File-size summary for this encrypted vault only. The scope is fixed at
/// entry so a switch between account settings and a chat cannot widen it.
final class AvaStorageController: UITableViewController {
    private let archive: AvaArchiveAccess
    private let peer: Int64?
    private var snapshot: AvaStorageSnapshot?
    private var kinds: [AvaMediaKind] = []
    private var selected = Set<AvaMediaKind>()
    private var busy = false
    private let loading = UIActivityIndicatorView(style: .medium)

    init(archive: AvaArchiveAccess, peer: Int64?) {
        self.archive = archive
        self.peer = peer
        super.init(style: .insetGrouped)
        title = peer == nil ? "Место в архиве" : "Файлы чата"
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.estimatedRowHeight = 58
        tableView.backgroundView = loading
        refresh()
    }

    private func refresh() {
        busy = true
        if snapshot == nil { loading.startAnimating() }
        archive.mediaInventory(peer: peer) { [weak self] result in
            guard let self else { return }
            self.loading.stopAnimating()
            self.busy = false
            self.selected.removeAll()
            switch result {
            case let .success(value):
                self.snapshot = value
                self.kinds = AvaMediaKind.allCases.filter { value.byKind[$0] != nil }
            case .failure:
                self.snapshot = nil
                self.kinds = []
                let button = UIButton(type: .system)
                button.setTitle("Повторить загрузку", for: .normal)
                button.addTarget(self, action: #selector(self.retry), for: .touchUpInside)
                self.tableView.backgroundView = button
            }
            self.tableView.reloadData()
        }
    }

    @objc private func retry() {
        guard !busy else { return }
        tableView.backgroundView = loading
        refresh()
    }

    private func format(_ amount: AvaStorageAmount) -> String {
        ByteCountFormatter.string(fromByteCount: amount.bytes, countStyle: .file)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        guard snapshot != nil else { return 0 }
        return kinds.isEmpty ? 1 : 3
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return (snapshot?.preserved.count ?? 0) > 0 ? 2 : 1
        case 1: return kinds.count
        default: return 1
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return peer == nil ? "На этом iPhone · Этот аккаунт" : "На этом iPhone · Этот чат"
        case 1: return "Выберите, что удалить"
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return kinds.isEmpty ? "Нет вложений для выборочной очистки." : "Объём файлов без индекса и шифрования. Повторы одного файла в правках посчитаны один раз."
        case 2:
            return "Текст, правки, эмодзи и одноразовые медиа останутся. Файлы в Telegram и в «Фото» не изменятся."
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        guard let snapshot else { return cell }
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        if indexPath.section == 0 {
            cell.selectionStyle = .none
            if indexPath.row == 0 {
                content.text = format(snapshot.total)
                content.textProperties.font = .preferredFont(forTextStyle: .title1)
                content.secondaryText = "Файлов · \(snapshot.total.count)   Сообщений · \(snapshot.messages)\nПравок · \(snapshot.revisions)"
                content.image = UIImage(systemName: "internaldrive.fill")
            } else {
                content.text = "Останется · " + format(snapshot.preserved)
                content.secondaryText = "Эмодзи и одноразовые медиа"
                content.image = UIImage(systemName: "lock.fill")
                content.imageProperties.tintColor = .secondaryLabel
            }
        } else if indexPath.section == 1 {
            let kind = kinds[indexPath.row]
            let details = kind.presentation
            content.text = details.0
            content.image = UIImage(systemName: details.1)
            if let amount = snapshot.byKind[kind] {
                content.secondaryText = format(amount) + " · файлов " + String(amount.count)
            }
            cell.accessoryType = selected.contains(kind) ? .checkmark : .none
            cell.accessibilityTraits = selected.contains(kind) ? [.button, .selected] : .button
        } else {
            let amount = snapshot.amount(for: selected)
            let enabled = !busy && amount.count > 0
            content.text = busy ? "Очистка…" : enabled ? "Удалить · " + format(amount) : "Удалить выбранное"
            content.textProperties.alignment = .center
            content.textProperties.color = enabled ? .systemRed : .secondaryLabel
            cell.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
            if !enabled { cell.selectionStyle = .none }
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard !busy, let snapshot else { return }
        if indexPath.section == 1 {
            let kind = kinds[indexPath.row]
            if !selected.insert(kind).inserted { selected.remove(kind) }
            tableView.reloadRows(at: [indexPath, IndexPath(row: 0, section: 2)], with: .none)
        } else if indexPath.section == 2, !selected.isEmpty {
            let chosen = selected
            let amount = snapshot.amount(for: chosen)
            let names = kinds.filter(chosen.contains).map { $0.presentation.0 }.joined(separator: ", ")
            let scope = peer == nil ? "во всех чатах этого аккаунта" : "в этом чате"
            avaConfirm("Удалить копии \(scope)?",
                       detail: "\(names)\nФайлов · \(amount.count)  (\(format(amount)))\n\nИз архива исчезнут только выбранные вложения. Если оригинал уже удалён, восстановить его будет нельзя.",
                       button: "Удалить", destructive: true) { [weak self] in
                guard let self, !self.busy else { return }
                self.busy = true
                self.tableView.reloadData()
                self.archive.removeMedia(snapshot, kinds: chosen) { [weak self] result in
                    guard let self else { return }
                    self.refresh()
                    guard self.viewIfLoaded?.window != nil else { return }
                    switch result {
                    case let .success(removed):
                        self.avaAlert("Очистка завершена", "Удалено файлов · \(removed.count)\nОбъём · \(self.format(removed))")
                    case .failure:
                        self.avaAlert("Очистка не завершена", "Разблокируйте устройство и проверьте оставшиеся файлы в списке.")
                    }
                }
            }
        }
    }
}
