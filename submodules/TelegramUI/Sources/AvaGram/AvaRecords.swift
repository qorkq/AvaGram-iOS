import Foundation
import QuickLook
#if canImport(GalleryUI)
import GalleryUI
#endif
import AVFoundation
import AVKit
#if canImport(ConvertOpusToAAC)
import ConvertOpusToAAC
import SwiftSignalKit
#endif
import UIKit
#if canImport(TelegramCore)
import TelegramCore
#endif

private let avaDateFormatter: DateFormatter = {
    let value = DateFormatter()
    value.locale = Locale(identifier: "ru_RU")
    value.dateStyle = .medium
    value.timeStyle = .short
    return value
}()

private func avaDate(_ timestamp: Int32) -> String {
    avaDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
}

final class AvaRecordList: UITableViewController, UISearchResultsUpdating {
    private let archive: AvaArchiveAccess
    private let peer: Int64?
    private var records: [AvaRecord] = []
    private var visible: [AvaArchiveHit] = []
    private let searchQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "AvaGram.archive.search"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var searchVersion = 0
    private let selector = UISegmentedControl(items: ["Удалены", "Правки", "1 раз", "Все"])
    private let search = UISearchController(searchResultsController: nil)
    private var request = 0

    init(archive: AvaArchiveAccess, peer: Int64?) {
        self.archive = archive
        self.peer = peer
        super.init(style: .insetGrouped)
        title = peer == nil ? "Весь архив" : "Архив чата"
    }
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        definesPresentationContext = true
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "Текст, имя или файл"
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        tableView.estimatedRowHeight = 85
        selector.selectedSegmentIndex = 0
        selector.addTarget(self, action: #selector(filter), for: .valueChanged)
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 48))
        selector.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(selector)
        NSLayoutConstraint.activate([
            selector.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            selector.leadingAnchor.constraint(equalTo: header.layoutMarginsGuide.leadingAnchor),
            selector.trailingAnchor.constraint(equalTo: header.layoutMarginsGuide.trailingAnchor)
        ])
        tableView.tableHeaderView = header
        NotificationCenter.default.addObserver(self, selector: #selector(load), name: .avaArchiveChanged, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); load() }

    @objc private func load() {
        request += 1
        let expected = request
        archive.list(peer: peer) { [weak self] result in
            guard let self, self.request == expected else { return }
            switch result {
            case let .success(rows):
                self.records = rows
                self.filter()
            case .failure:
                self.searchVersion += 1
                self.searchQueue.cancelAllOperations()
                self.records = []
                self.visible = []
                self.tableView.reloadData()
                self.empty("Архив недоступен. Разблокируйте устройство и откройте его снова.")
            }
        }
    }

    func updateSearchResults(for searchController: UISearchController) { filter() }

    private func empty(_ message: String?) {
        guard let message else { tableView.backgroundView = nil; return }
        let wrapper = UIView()
        let label = UILabel()
        label.numberOfLines = 0
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.text = message
        wrapper.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor), label.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 330),
            label.widthAnchor.constraint(lessThanOrEqualTo: wrapper.widthAnchor, multiplier: 0.82)
        ])
        tableView.backgroundView = wrapper
    }

    @objc private func filter() {
        let term = search.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let segment = selector.selectedSegmentIndex
        searchVersion += 1
        let expected = searchVersion
        searchQueue.cancelAllOperations()
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation, records] in
            var hits: [AvaArchiveHit] = []
            for row in records {
                guard operation?.isCancelled == false else { return }
                switch segment {
                case 0: if row.removedAt == nil { continue }
                case 1: if !row.isEdited { continue }
                case 2: if !row.viewOnce { continue }
                default: break
                }
                if let hit = AvaArchiveHit.find(in: row, term: term) { hits.append(hit) }
            }
            DispatchQueue.main.async { [weak self, hits] in
                guard let self, self.searchVersion == expected else { return }
                self.visible = hits
                self.displayResults(term: term, segment: segment)
            }
        }
        searchQueue.addOperation(operation)
    }

    private func displayResults(term: String, segment: Int) {
        let prompts = ["Здесь появятся сообщения, которые исчезли из чата после сохранения на этом iPhone.",
                       "Здесь появятся сообщения, для которых сохранилось несколько версий.",
                       "Здесь появятся сохранённые одноразовые медиа. Чтобы добавить фото до просмотра, удерживайте его в чате и выберите «Сохранить в AvaGram».",
                       "Пока нет сохранённых сообщений. Откройте переписку с включённым архивом."]
        empty(visible.isEmpty ? (term.isEmpty ? prompts[max(0, min(segment, 3))] : "По этому запросу ничего не найдено.") : nil)
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { visible.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let hit = visible[indexPath.row]
        let row = hit.record
        let version = row.versions[hit.revision]
        let cell = tableView.dequeueReusableCell(withIdentifier: "message") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "message")
        var data = cell.defaultContentConfiguration()
        let labels = version.attachments.map { $0.kind + ($0.isStored ? "" : " · без файла") }
        let name = peer == nil && row.chat != row.sender ? "\(row.chat) · \(row.sender)" : row.sender
        let date = avaDate(row.sentAt)
        data.text = name
        data.textProperties.font = .preferredFont(forTextStyle: .headline)
        data.textProperties.numberOfLines = 2
        let context = hit.revision < row.versions.count - 1 ? "Версия \(hit.revision + 1) из \(row.versions.count) · " : ""
        data.secondaryText = [context + (hit.file ?? hit.excerpt ?? version.text), labels.joined(separator: ", "), date].filter { !$0.isEmpty }.joined(separator: "\n")
        data.secondaryTextProperties.numberOfLines = hit.excerpt != nil || hit.file != nil ? 7 : 4
        data.secondaryTextProperties.color = .secondaryLabel
        data.image = UIImage(systemName: row.viewOnce ? "1.circle" : row.removedAt != nil ? "trash" : row.isEdited ? "pencil.circle" : "bubble.left")
        data.imageProperties.tintColor = row.removedAt != nil ? .systemOrange : .systemBlue
        data.imageProperties.reservedLayoutSize = CGSize(width: 24, height: 24)
        cell.accessoryType = .disclosureIndicator
        cell.contentConfiguration = data
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard visible.indices.contains(indexPath.row) else { return }
        let hit = visible[indexPath.row]
        let detail = AvaRecordDetail(archive: archive, record: hit.record, match: hit.revision)
        navigationController?.pushViewController(detail, animated: true)
    }
}

/// The two texts are always kept separate. Even with colour filters or
/// VoiceOver, "Было" and "Стало" describe which revision is being read.
final class AvaEditComparison: UITableViewController {
    private let previous: AvaRevision
    private let after: AvaRevision
    private let original: AvaRevision?
    private var before: AvaRevision
    private var difference: AvaTextDiff

    init(before: AvaRevision, after: AvaRevision, original: AvaRevision?) {
        self.previous = before
        self.before = before
        self.after = after
        self.original = original
        self.difference = AvaTextDiff.compare(old: before.text, new: after.text)
        super.init(style: .insetGrouped)
        title = "Что изменилось"
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        if original != nil {
            let control = UISegmentedControl(items: ["С предыдущей", "С исходной"])
            control.selectedSegmentIndex = 0
            control.addTarget(self, action: #selector(changeSource(_:)), for: .valueChanged)
            let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 48))
            control.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(control)
            NSLayoutConstraint.activate([
                control.leadingAnchor.constraint(equalTo: header.layoutMarginsGuide.leadingAnchor),
                control.trailingAnchor.constraint(equalTo: header.layoutMarginsGuide.trailingAnchor),
                control.centerYAnchor.constraint(equalTo: header.centerYAnchor)
            ])
            tableView.tableHeaderView = header
        }
    }

    @objc private func changeSource(_ sender: UISegmentedControl) {
        before = sender.selectedSegmentIndex == 1 ? original ?? previous : previous
        difference = AvaTextDiff.compare(old: before.text, new: after.text)
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let version = section == 0 ? before : after
        return 1 + version.attachments.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let version = section == 0 ? before : after
        return (section == 0 ? "Было" : "Стало") + " · " + avaDate(version.editedAt)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 1 else { return nil }
        var lines: [String] = []
        if !difference.removed.isEmpty { lines.append("Зачёркнуто то, что убрали.") }
        if !difference.added.isEmpty { lines.append("Подчёркнуто то, что добавили.") }
        if before.text == after.text, before.entities != after.entities { lines.append("Изменились оформление или эмодзи.") }
        if before.attachments.map(\.resource) != after.attachments.map(\.resource) { lines.append("Изменились вложения.") }
        return lines.joined(separator: "\n")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.selectionStyle = .none
        let old = indexPath.section == 0
        let version = old ? before : after
        var data = cell.defaultContentConfiguration()
        data.textProperties.numberOfLines = 0
        data.secondaryTextProperties.numberOfLines = 0
        if indexPath.row == 0 {
            if version.text.isEmpty {
                data.text = "Без текста"
                data.textProperties.color = .secondaryLabel
            } else {
                let ranges = old ? difference.removed : difference.added
                let text = NSMutableAttributedString(string: version.text)
                let tint: UIColor = old ? .systemRed : .systemGreen
                let mark: NSAttributedString.Key = old ? .strikethroughStyle : .underlineStyle
                for range in ranges {
                    text.addAttributes([.backgroundColor: tint.withAlphaComponent(0.18), mark: NSUnderlineStyle.single.rawValue], range: range)
                }
                data.attributedText = text
                if !ranges.isEmpty {
                    let modified = ranges.map { (version.text as NSString).substring(with: $0) }.joined(separator: ", ")
                    cell.accessibilityLabel = version.text + (old ? ". Убрали. " : ". Добавили. ") + modified
                }
            }
        } else {
            let item = version.attachments[indexPath.row - 1]
            let other = old ? after : before
            let retained = other.attachments.contains { $0.resource == item.resource }
            data.text = item.name
            data.secondaryText = item.kind + (retained ? " · без изменений" : old ? " · убрали" : " · добавили")
            data.image = UIImage(systemName: retained ? "paperclip" : old ? "minus.circle" : "plus.circle")
            data.imageProperties.tintColor = retained ? .secondaryLabel : old ? .systemRed : .systemGreen
        }
        cell.contentConfiguration = data
        return cell
    }
}

private final class AvaPreview: QLPreviewController, QLPreviewControllerDataSource {
    private let url: URL
    init(url: URL) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
        dataSource = self
    }
    required init?(coder: NSCoder) { return nil }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private final class AvaLocalPlayer: AVPlayer, @unchecked Sendable {
    var temporaryFolder: URL?
    deinit {
        if let temporaryFolder { try? FileManager.default.removeItem(at: temporaryFolder) }
    }
}

enum AvaOpenAttachment {
    static func open(_ item: AvaAttachment, record: AvaRecord, archive: AvaArchiveAccess,
                     from presenter: UIViewController, source: UIView? = nil, completion: @escaping () -> Void = {}) {
        archive.export(record.key, item: item) { [weak presenter, weak source] result in
            guard let presenter, presenter.viewIfLoaded?.window != nil else {
                if case let .success(url) = result { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                completion()
                return
            }
            guard case let .success(url) = result else {
                completion()
                presenter.avaAlert("Не удалось открыть файл", "Проверьте свободное место и доступ к архиву. Повреждённые вложения не открываются.")
                return
            }
            let folder = url.deletingLastPathComponent()
            let presentFile: (URL, Bool) -> Void = { [weak presenter, weak source] file, playable in
                completion()
                guard let presenter, presenter.presentedViewController == nil, presenter.viewIfLoaded?.window != nil else {
                    try? FileManager.default.removeItem(at: folder)
                    return
                }
                if playable {
                    let screen = AVPlayerViewController()
                    let player = AvaLocalPlayer(url: file)
                    player.temporaryFolder = folder
                    screen.player = player
                    presenter.present(screen, animated: true) { player.play() }
                } else if QLPreviewController.canPreview(file as NSURL) {
                    presenter.present(AvaPreview(url: file), animated: true)
                } else {
                    let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                    share.popoverPresentationController?.sourceView = source ?? presenter.view
                    share.completionWithItemsHandler = { _,_,_,_ in try? FileManager.default.removeItem(at: folder) }
                    presenter.present(share, animated: true)
                }
            }
            #if canImport(ConvertOpusToAAC)
            if item.kind == "Голосовое" || item.mimeType == "audio/ogg" {
                let target = folder.appendingPathComponent(UUID().uuidString + ".m4a")
                let _ = (convertOpusToAAC(sourcePath: url.path, allocateTempFile: { target.path })
                         |> deliverOnMainQueue).startStandalone(next: { path in
                    guard let path, FileManager.default.fileExists(atPath: path) else {
                        presentFile(url, false)
                        return
                    }
                    presentFile(URL(fileURLWithPath: path), true)
                })
                return
            }
            #endif
            let play = ["mp4", "mov", "m4v", "mp3", "m4a", "aac", "wav", "flac"].contains(url.pathExtension.lowercased())
            presentFile(url, play)
        }
    }
}

final class AvaRecordDetail: UITableViewController {
    private let archive: AvaArchiveAccess
    private var record: AvaRecord
    private var versions: [AvaRevision]
    private var exporting = false
    private var actions: AvaMediaActions?
    private var initialSection: Int?

    init(archive: AvaArchiveAccess, record: AvaRecord, match: Int? = nil) {
        self.archive = archive
        self.record = record
        versions = Array(record.versions.reversed())
        if let match, record.versions.indices.contains(match), match < record.versions.count - 1 {
            initialSection = record.versions.count - match - 1
        }
        super.init(style: .insetGrouped)
        title = record.sender
    }
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdAttachment(_:)))
        hold.minimumPressDuration = 0.43
        tableView.addGestureRecognizer(hold)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshRecord), name: .avaArchiveChanged, object: nil)
        refreshActions()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let section = initialSection, versions.indices.contains(section), tableView.numberOfRows(inSection: section) > 0 {
            initialSection = nil
            tableView.layoutIfNeeded()
            tableView.scrollToRow(at: IndexPath(row: 0, section: section), at: .top, animated: false)
        }
    }

    private func refreshActions() {
        var buttons = [UIBarButtonItem(barButtonSystemItem: .trash, target: self, action: #selector(erase))]
        if record.latest.attachments.contains(where: { $0.isStored }) {
            let save = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.down"), style: .plain, target: self, action: #selector(saveLatest))
            save.accessibilityLabel = "Сохранить вложение"
            buttons.append(save)
        }
        navigationItem.rightBarButtonItems = buttons
    }

    @objc private func refreshRecord(_ notification: Notification) {
        guard notification.object as AnyObject? === archive, viewIfLoaded?.window != nil else { return }
        archive.lookup(record.key) { [weak self] current in
            guard let self, let current, self.record != current else { return }
            self.record = current
            self.versions = Array(current.versions.reversed())
            self.refreshActions()
            self.tableView.reloadData()
        }
    }

    @objc private func saveLatest() {
        if let item = record.latest.attachments.first(where: { $0.isStored }) { showActions(item, at: nil) }
    }

    @objc private func holdAttachment(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: tableView)
        guard gesture.state == .began, let index = tableView.indexPathForRow(at: point),
              let item = attachment(index), item.isStored else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        showActions(item, at: point)
    }

    private func showActions(_ item: AvaAttachment, at point: CGPoint?) {
        guard !exporting, presentedViewController == nil else { return }
        let kind: AvaMediaActions.Kind = item.kind == "Фото" ? .photo : ["Видео", "Кружок"].contains(item.kind) ? .video : .file
        let key = record.key
        let menu = AvaMediaActions(owner: self, kind: kind) { [archive] completion in
            archive.export(key, item: item, completion: completion)
        }
        self.actions = menu
        menu.show(at: point)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { versions.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let version = versions[section]
        return version.attachments.count + (version.text.isEmpty ? 0 : 1) + (section + 1 < versions.count ? 1 : 0)
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let lead: String
        if !record.isEdited { lead = record.chat }
        else if section == 0 { lead = "Последняя версия" }
        else if section == versions.count - 1 { lead = "Исходное сообщение" }
        else { lead = "Версия \(versions.count - section)" }
        return lead + " · " + avaDate(versions[section].editedAt)
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 0 else { return nil }
        var lines = ["Отправлено " + avaDate(record.sentAt)]
        if let removed = record.removedAt {
            lines.append("Исчезло из чата " + avaDateFormatter.string(from: removed))
        }
        if record.keptPhoto {
            if record.photoState == .reported { lines.append("Открытие отмечено на iPhone · копия в AvaGram") }
            else { lines.append("Фото сохранено до удаления вручную") }
        } else if record.viewOnce { lines.append("Одноразовое медиа") }
        if record.versions.contains(where: { $0.attachments.contains(where: { $0.isStored }) }) {
            lines.append("Удерживайте вложение, чтобы сохранить или отправить копию.")
        }
        if record.isEdited { lines.append("Версий в архиве — \(record.versions.count)") }
        return lines.joined(separator: "\n")
    }

    private func attachment(_ index: IndexPath) -> AvaAttachment? {
        let version = versions[index.section]
        let i = index.row - (version.text.isEmpty ? 0 : 1)
        return version.attachments.indices.contains(i) ? version.attachments[i] : nil
    }

    private func isComparison(_ index: IndexPath) -> Bool {
        let version = versions[index.section]
        return index.section + 1 < versions.count && index.row == version.attachments.count + (version.text.isEmpty ? 0 : 1)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var data = cell.defaultContentConfiguration()
        data.textProperties.numberOfLines = 0
        data.secondaryTextProperties.numberOfLines = 0
        if isComparison(indexPath) {
            data.text = versions.count == 2 ? "Сравнить версии" : "Сравнить с предыдущей"
            data.textProperties.color = .systemBlue
            data.image = UIImage(systemName: "arrow.left.arrow.right")
            cell.accessoryType = .disclosureIndicator
        } else if let item = attachment(indexPath) {
            data.text = item.name
            data.image = UIImage(systemName: item.isStored ? "paperclip" : "icloud.slash")
            if let bytes = item.bytes {
                data.secondaryText = item.kind + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                cell.accessoryType = .disclosureIndicator
            } else {
                data.secondaryText = record.wasCleared(item.resource) ? "Файл удалён при очистке архива." : "Файл не попал в архив. Возможно, он ещё загружается или превышает лимит."
                cell.selectionStyle = .none
            }
        } else {
            data.text = versions[indexPath.section].text
            data.secondaryText = "Нажмите, чтобы скопировать"
        }
        data.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = data
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if isComparison(indexPath) {
            let before = versions[indexPath.section + 1]
            let after = versions[indexPath.section]
            let original = indexPath.section + 2 < versions.count ? versions.last : nil
            navigationController?.pushViewController(AvaEditComparison(before: before, after: after, original: original), animated: true)
            return
        }
        guard let item = attachment(indexPath) else {
            UIPasteboard.general.setItems([["public.utf8-plain-text": versions[indexPath.section].text]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
            avaAlert("Текст скопирован", "Через две минуты iPhone очистит эту копию из буфера обмена.")
            return
        }
        guard item.isStored, !exporting else { return }
        exporting = true
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        tableView.cellForRow(at: indexPath)?.accessoryView = spinner
        AvaOpenAttachment.open(item, record: record, archive: archive, from: self, source: tableView.cellForRow(at: indexPath)) { [weak self] in
            guard let self else { return }
            self.exporting = false
            self.tableView.cellForRow(at: indexPath)?.accessoryView = nil
        }
    }

    @objc private func erase() {
        avaConfirm("Удалить копию?", detail: "Все версии сообщения и его файлы исчезнут из архива.", button: "Удалить", destructive: true) { [weak self] in
            guard let self else { return }
            self.archive.erase(self.record.key) { [weak self] result in
                switch result {
                case .success:
                    if let navigation = self?.navigationController, navigation.viewControllers.count == 1 { navigation.dismiss(animated: true) }
                    else { self?.navigationController?.popViewController(animated: true) }
                case .failure: self?.avaAlert("Запись не удалена", "Разблокируйте устройство и попробуйте снова.")
                }
            }
        }
    }
}
