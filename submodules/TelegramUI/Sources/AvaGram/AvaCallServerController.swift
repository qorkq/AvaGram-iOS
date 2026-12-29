import UIKit

/// The server is a device-wide setting, independent of the active Telegram chat.
final class AvaCallServerController: UITableViewController, UITextFieldDelegate {
    private let field = UITextField()
    private let editingCell = UITableViewCell(style: .default, reuseIdentifier: nil)
    private let submitCell = UITableViewCell(style: .default, reuseIdentifier: nil)
    private var check: Task<Void, Never>?
    private var feedback: (text: String, success: Bool)?
    private var input: String { field.text ?? "" }

    init() {
        super.init(style: .insetGrouped)
        title = "Сервер AvaCall"
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.keyboardDismissMode = .interactive
        tableView.estimatedRowHeight = 52
        field.text = AvaWire.host
        field.accessibilityIdentifier = "AvaCall.serverHost"
        field.accessibilityLabel = "Домен сервера"
        field.placeholder = "calls.example.org"
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.keyboardType = .URL
        field.returnKeyType = .go
        field.clearButtonMode = .whileEditing
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.textAlignment = .left
        field.delegate = self
        field.addTarget(self, action: #selector(edited), for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        editingCell.selectionStyle = .none
        editingCell.contentView.addSubview(field)
        let margins = editingCell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            field.topAnchor.constraint(equalTo: editingCell.contentView.topAnchor, constant: 6),
            field.bottomAnchor.constraint(equalTo: editingCell.contentView.bottomAnchor, constant: -6),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)
        ])
        submitCell.accessibilityIdentifier = "AvaCall.verifyHost"
        submitCell.accessibilityTraits = .button
        NotificationCenter.default.addObserver(self, selector: #selector(cancelCheck),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        updateSubmit()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelCheck()
    }

    @objc private func cancelCheck() {
        guard let check else { return }
        check.cancel()
        self.check = nil
        updateSubmit()
    }

    @objc private func edited() {
        let hadFeedback = feedback != nil
        feedback = nil
        updateSubmit()
        guard hadFeedback else { return }
        // UIKit can keep a snapshot of the old row during reloadSections,
        // even with .none. Remove it before moving the guidance below it.
        let path = IndexPath(row: 0, section: 1)
        tableView.cellForRow(at: path)?.isHidden = true
        UIView.performWithoutAnimation {
            tableView.deleteRows(at: [path], with: .none)
            tableView.layoutIfNeeded()
        }
    }

    private func updateSubmit() {
        let busy = check != nil
        field.isEnabled = !busy
        var content = submitCell.defaultContentConfiguration()
        content.text = busy ? "Проверка…" : (AvaWire.normalizedHost(input) == AvaWire.host ? "Проверить соединение" : "Проверить и сохранить")
        content.textProperties.color = busy ? .secondaryLabel : view.tintColor
        content.textProperties.numberOfLines = 0
        submitCell.contentConfiguration = content
        submitCell.selectionStyle = busy ? .none : .default
        if busy {
            let progress = UIActivityIndicatorView(style: .medium)
            progress.startAnimating()
            submitCell.accessoryView = progress
        } else {
            submitCell.accessoryView = nil
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 2
        case 1: return feedback == nil ? 0 : 1
        default: return AvaWire.host == AvaWire.defaultHost ? 0 : 1
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "Домен сервера" : nil
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return "Адрес для всех аккаунтов на этом iPhone. При смене сервера ключи и привязки контактов сохранятся."
        case 2: return "Если вы используете уведомления через экран «Домой», после переезда добавьте AvaCall с нового домена и подключите уведомления заново."
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        if path.section == 0 { return path.row == 0 ? editingCell : submitCell }
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if path.section == 1, let feedback {
            content.text = feedback.success ? "Сервер проверен" : "Адрес не изменён"
            content.secondaryText = feedback.text
            content.image = UIImage(systemName: feedback.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = feedback.success ? .systemGreen : .systemOrange
            cell.selectionStyle = .none
            cell.accessibilityIdentifier = feedback.success ? "AvaCall.hostSuccess" : "AvaCall.hostError"
        } else {
            content.text = "Вернуть исходный домен"
            content.textProperties.color = view.tintColor
            content.secondaryText = AvaWire.defaultHost
            cell.accessibilityTraits = .button
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: false)
        guard check == nil else { return }
        if path.section == 0 {
            if path.row == 0 { field.becomeFirstResponder() } else { submit() }
        } else if path.section == 2 {
            field.text = AvaWire.defaultHost
            edited()
            submit()
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        submit()
        return true
    }

    private func finish(_ text: String, success: Bool) {
        check = nil
        feedback = (text, success)
        updateSubmit()
        tableView.reloadData()
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func submit() {
        guard check == nil else { return }
        field.resignFirstResponder()
        guard let host = AvaWire.normalizedHost(input) else {
            finish(AvaCallTransport.Failure.invalid.localizedDescription, success: false)
            return
        }
        let changed = AvaWire.host != host
        field.text = host
        feedback = nil
        check = Task { @MainActor [weak self] in
            do {
                try await AvaCallClient.shared.changeServer(to: host)
                guard !Task.isCancelled else { return }
                self?.finish(changed ? "Сохранён новый домен \(host)." : "Сервер \(host) доступен.", success: true)
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(error.localizedDescription + "\nТекущий домен — " + AvaWire.host, success: false)
            }
        }
        updateSubmit()
        tableView.reloadData()
    }
}
