import Foundation
import Photos
import UIKit

/// The caller supplies a unique, protected export directory. The photo library,
/// document picker and share extension each get their own short-lived file.
public final class AvaMediaActions: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    public typealias Load = (@escaping (Result<URL, Error>) -> Void) -> Void
    public enum Kind { case photo, video, file }
    private enum Destination { case photos, files, share }

    private weak var owner: UIViewController?
    private let kind: Kind
    private let load: Load
    private let burn: (() -> Void)?
    private let cancelLoad: (() -> Void)?
    private var request: UUID?
    private var exported: URL?
    private weak var picker: UIDocumentPickerViewController?
    private weak var progress: UIAlertController?

    public init(owner: UIViewController, kind: Kind, burn: (() -> Void)? = nil,
                cancel: (() -> Void)? = nil, load: @escaping Load) {
        self.owner = owner
        self.burn = burn
        self.cancelLoad = cancel
        self.kind = kind
        self.load = load
        super.init()
    }

    deinit {
        if request != nil { cancelLoad?() }
        Self.clean(exported)
    }

    public static func confirmBurn(from owner: UIViewController, action: @escaping () -> Void) {
        let show = { [weak owner] in
            guard let owner, owner.viewIfLoaded?.window != nil, owner.presentedViewController == nil else { return }
            let alert = UIAlertController(title: "Сжечь фото?",
                message: "AvaGram сначала проверит сохранённый оригинал, затем отправит в Telegram отметку об открытии. Фото останется в архиве, его можно будет скачать снова.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Отмена", style: .cancel))
            alert.addAction(UIAlertAction(title: "Сжечь", style: .destructive) { _ in action() })
            owner.present(alert, animated: true)
        }
        if let sheet = owner.presentedViewController as? UIAlertController {
            if sheet.isBeingDismissed, let coordinator = sheet.transitionCoordinator,
               coordinator.animate(alongsideTransition: nil, completion: { _ in show() }) { return }
            if sheet.isBeingDismissed { DispatchQueue.main.async(execute: show) }
            else { sheet.dismiss(animated: true, completion: show) }
        } else { show() }
    }

    private static func clean(_ url: URL?) {
        guard let url else { return }
        // Never remove a parent directory provided by an external file picker.
        guard UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func anchor(_ controller: UIViewController, in view: UIView, point: CGPoint?) {
        guard let popover = controller.popoverPresentationController else { return }
        popover.sourceView = view
        let p = point ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        popover.sourceRect = CGRect(x: p.x, y: p.y, width: 1.0, height: 1.0)
        if point == nil { popover.permittedArrowDirections = [] }
    }

    public func show(at point: CGPoint? = nil) {
        guard request == nil, exported == nil, let owner, owner.viewIfLoaded?.window != nil,
              owner.presentedViewController == nil else { return }
        let menu = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        if kind != .file {
            menu.addAction(UIAlertAction(title: "Сохранить в «Фото»", style: .default) { [weak self] _ in
                self?.prepare(.photos)
            })
        }
        menu.addAction(UIAlertAction(title: "Сохранить в «Файлы»", style: .default) { [weak self] _ in
            self?.prepare(.files)
        })
        menu.addAction(UIAlertAction(title: "Поделиться…", style: .default) { [weak self] _ in
            self?.prepare(.share)
        })
        if let burn {
            menu.addAction(UIAlertAction(title: "Сжечь", style: .destructive) { [weak owner] _ in
                guard let owner else { return }
                Self.confirmBurn(from: owner, action: burn)
            })
        }
        menu.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        anchor(menu, in: owner.view, point: point)
        owner.present(menu, animated: true)
    }

    private func prepare(_ destination: Destination) {
        guard request == nil else { return }
        let token = UUID()
        request = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.request == token, let owner = self.owner, owner.viewIfLoaded?.window != nil,
                  owner.presentedViewController == nil else { return }
            let alert = UIAlertController(title: "Загружаем оригинал…", message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Отмена", style: .cancel) { [weak self] _ in
                self?.request = nil
                self?.cancelLoad?()
            })
            self.progress = alert
            owner.present(alert, animated: true)
        }
        load { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.request == token else {
                    if case let .success(url) = result { Self.clean(url) }
                    return
                }
                self.request = nil
                let send = { [weak self] in
                    guard let self, let owner = self.owner, owner.viewIfLoaded?.window != nil else {
                        if case let .success(url) = result { Self.clean(url) }
                        return
                    }
                    guard case let .success(url) = result else {
                        self.message("Не удалось получить оригинал", "Проверьте соединение и место на iPhone. Если файл ещё загружается, повторите попытку.")
                        return
                    }
                    self.deliver(url, to: destination, owner: owner)
                }
                if let progress = self.progress {
                    progress.dismiss(animated: true, completion: send)
                } else if let sheet = self.owner?.presentedViewController, sheet.isBeingDismissed,
                          let transition = sheet.transitionCoordinator {
                    if !transition.animate(alongsideTransition: nil, completion: { _ in send() }) { send() }
                } else {
                    send()
                }
            }
        }
    }

    private func deliver(_ url: URL, to destination: Destination, owner: UIViewController) {
        guard owner.presentedViewController == nil else { Self.clean(url); return }
        switch destination {
        case .photos:
            let video = kind == .video
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
                guard status == .authorized || status == .limited else {
                    Self.clean(url)
                    DispatchQueue.main.async {
                        self?.message("Нет доступа к «Фото»", "Разрешите AvaGram добавлять снимки в настройках iPhone или выберите «Сохранить в Файлы».")
                    }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    let asset = PHAssetCreationRequest.forAsset()
                    asset.addResource(with: video ? .video : .photo, fileURL: url, options: nil)
                }, completionHandler: { [weak self] success, _ in
                    Self.clean(url)
                    DispatchQueue.main.async {
                        if success {
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            self?.message("Сохранено в «Фото»", nil)
                        } else {
                            self?.message("Не удалось сохранить", "Попробуйте сохранить оригинал в «Файлы».")
                        }
                    }
                })
            }
        case .files:
            let dialog = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
            exported = url
            picker = dialog
            dialog.delegate = self
            dialog.presentationController?.delegate = self
            owner.present(dialog, animated: true)
        case .share:
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.completionWithItemsHandler = { _, _, _, _ in Self.clean(url) }
            anchor(share, in: owner.view, point: nil)
            owner.present(share, animated: true)
        }
    }

    private func message(_ title: String, _ detail: String?) {
        guard let owner, owner.viewIfLoaded?.window != nil, owner.presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Готово", style: .default))
        owner.present(alert, animated: true)
    }

    private func finishPicker(_ controller: UIViewController) {
        guard controller === picker else { return }
        Self.clean(exported)
        exported = nil
        picker = nil
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finishPicker(controller) }
    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finishPicker(controller) }
    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finishPicker(presentationController.presentedViewController) }
}
