import Foundation
import LiveKitWebRTC
import UIKit

final class AvaCallScreen: UIViewController {
    private let client: AvaCallClient
    private let call: AvaCallClient.Call
    private let background = CAGradientLayer()
    private let titleLabel = UILabel()
    private let state = UILabel()
    private let code = UILabel()
    private let identity = UILabel()
    private let video = LKRTCMTLVideoView(frame: .zero)
    private let preview = LKRTCMTLVideoView(frame: .zero)
    private weak var remoteTrack: LKRTCVideoTrack?
    private weak var localTrack: LKRTCVideoTrack?
    private let actions = UIStackView()
    private let controls = UIStackView()
    private var timer: Timer?
    private var finished = false
    private var idleWasDisabled = false
    private let accept = UIButton(type: .system)
    private let mute = UIButton(type: .system)
    private let speaker = UIButton(type: .system)
    private let camera = UIButton(type: .system)
    private let flip = UIButton(type: .system)
    private let end = UIButton(type: .system)

    init(client: AvaCallClient, call: AvaCallClient.Call) {
        self.client = client
        self.call = call
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    static func top() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first { $0.activationState == .foregroundInactive }
        var presenter = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
        while let next = presenter?.presentedViewController, !next.isBeingDismissed { presenter = next }
        return presenter
    }

    static func notice(_ message: String) {
        guard let presenter = top(), !(presenter is UIAlertController) else { return }
        let alert = UIAlertController(title: "AvaCall", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Понятно", style: .default))
        presenter.present(alert, animated: true)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(red: 0.035, green: 0.08, blue: 0.16, alpha: 1)
        background.colors = [UIColor(red: 0.11, green: 0.32, blue: 0.52, alpha: 1).cgColor,
                             UIColor(red: 0.045, green: 0.11, blue: 0.21, alpha: 1).cgColor, UIColor.black.cgColor]
        view.layer.insertSublayer(background, at: 0)
        let safe = view.safeAreaLayoutGuide
        titleLabel.text = call.peer.id
        titleLabel.font = .systemFont(ofSize: 33, weight: .semibold)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.54
        state.font = .monospacedDigitSystemFont(ofSize: 17, weight: .regular)
        state.numberOfLines = 3
        state.textColor = .white.withAlphaComponent(0.87)
        identity.text = String(call.peer.id.prefix(2)).uppercased()
        identity.font = .systemFont(ofSize: 50, weight: .medium)
        identity.backgroundColor = .white.withAlphaComponent(0.13)
        identity.layer.cornerRadius = 66
        identity.clipsToBounds = true
        code.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        code.text = "Код для сверки  " + call.code
        code.accessibilityLabel = "Сверьте с собеседником код " + call.code
        code.backgroundColor = UIColor.black.withAlphaComponent(0.36)
        code.layer.cornerRadius = 17
        code.clipsToBounds = true
        for label in [titleLabel, identity, code, state] {
            label.textAlignment = .center
            label.textColor = .white
            label.layer.shadowColor = UIColor.black.cgColor
            label.layer.shadowOffset = CGSize(width: 0, height: 1)
            label.layer.shadowRadius = 5
            label.layer.shadowOpacity = 0.35
        }
        video.videoContentMode = .scaleAspectFill
        video.clipsToBounds = true
        preview.videoContentMode = .scaleAspectFill
        preview.layer.cornerRadius = 16
        preview.layer.cornerCurve = .continuous
        preview.clipsToBounds = true
        let header = UIStackView(arrangedSubviews: [titleLabel, state])
        header.axis = .vertical
        header.spacing = 6
        let footer = UIStackView(arrangedSubviews: [code, controls, actions])
        footer.axis = .vertical
        footer.alignment = .center
        footer.spacing = 22
        for subview in [identity, video, preview, header, footer] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        for group in [controls, actions] {
            group.axis = .horizontal
            group.alignment = .center
            group.distribution = .equalSpacing
            group.spacing = group === controls ? 14 : 52
        }
        button(mute, icon: "mic.fill", title: "Микрофон", group: controls) { [weak self] in self?.client.toggleMute() }
        button(speaker, icon: "speaker.wave.2.fill", title: "Динамик", group: controls) { [weak self] in
            if let self { self.client.setSpeaker(!self.call.speaker) }
        }
        if call.video {
            button(camera, icon: "video.fill", title: "Камера", group: controls) { [weak self] in self?.client.toggleCamera() }
            button(flip, icon: "arrow.triangle.2.circlepath.camera.fill", title: "Сменить камеру", group: controls) { [weak self] in self?.call.media.switchCamera() }
        }
        button(end, icon: "phone.down.fill", title: "Завершить", group: actions, color: .systemRed) { [weak self] in self?.client.hangUp() }
        button(accept, icon: "phone.fill", title: "Ответить", group: actions, color: .systemGreen) { [weak self] in self?.client.answer() }
        let avatarY = identity.centerYAnchor.constraint(equalTo: safe.centerYAnchor, constant: -42)
        avatarY.priority = .defaultHigh
        let previewY = preview.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -18)
        previewY.priority = .defaultHigh
        let headerOffset = header.topAnchor.constraint(equalTo: safe.topAnchor, constant: 28)
        headerOffset.priority = .defaultHigh
        NSLayoutConstraint.activate([
            headerOffset, header.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20), header.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            identity.widthAnchor.constraint(equalToConstant: 132), identity.heightAnchor.constraint(equalToConstant: 132),
            avatarY, identity.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            video.topAnchor.constraint(equalTo: view.topAnchor), video.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            video.bottomAnchor.constraint(equalTo: view.bottomAnchor), video.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            preview.widthAnchor.constraint(equalToConstant: 94), preview.heightAnchor.constraint(equalToConstant: 134),
            preview.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16), previewY,
            code.widthAnchor.constraint(equalToConstant: 234), code.heightAnchor.constraint(equalToConstant: 34),
            footer.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18), footer.centerXAnchor.constraint(equalTo: safe.centerXAnchor)
        ])
        update()
    }

    private func button(_ button: UIButton, icon: String, title: String, group: UIStackView, color: UIColor? = nil, action: @escaping () -> Void) {
        let size: CGFloat = group === actions ? 68 : 54
        button.accessibilityLabel = title
        button.setImage(UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)), for: .normal)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        button.tintColor = .white
        button.layer.cornerRadius = size / 2
        button.backgroundColor = color ?? UIColor(white: 0.21, alpha: 0.88)
        group.addArrangedSubview(button)
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: size), button.heightAnchor.constraint(equalToConstant: size)])
    }

    private func select(_ button: UIButton, active: Bool, icon: String) {
        button.setImage(UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .medium)), for: .normal)
        button.tintColor = active ? .black : .white
        button.backgroundColor = active ? .white : UIColor(white: 0.21, alpha: 0.88)
        button.accessibilityValue = active ? "Включено" : "Выключено"
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        background.frame = view.bounds
        let compact = view.bounds.height < 500
        identity.isHidden = compact
        preview.isHidden = compact || !call.cameraEnabled || localTrack == nil || finished
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        idleWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        if finished { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        timer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = idleWasDisabled
    }

    private func tick() {
        guard !finished else { return }
        if let date = call.connectedAt {
            let duration = max(0, Int(Date().timeIntervalSince(date)))
            state.text = String(format: "%02d:%02d · Защищено", duration / 60, duration % 60)
        } else { state.text = call.phase }
    }

    func update() {
        guard isViewLoaded && !finished else { return }
        tick()
        accept.isHidden = call.caller || !call.incomingReady || call.requestedMicrophone
        accept.isEnabled = !call.waitingForAnswerAction && !call.ending
        end.isEnabled = !call.ending
        end.accessibilityLabel = call.caller || call.requestedMicrophone ? "Завершить" : "Отклонить"
        controls.isHidden = !call.accepted
        code.isHidden = call.connectedAt == nil
        select(mute, active: call.muted, icon: call.muted ? "mic.slash.fill" : "mic.fill")
        mute.accessibilityLabel = call.muted ? "Включить микрофон" : "Выключить микрофон"
        select(speaker, active: call.speaker, icon: "speaker.wave.2.fill")
        select(camera, active: !call.cameraEnabled, icon: call.cameraEnabled ? "video.fill" : "video.slash.fill")
        camera.accessibilityLabel = call.cameraEnabled ? "Выключить камеру" : "Включить камеру"
        flip.isEnabled = call.cameraEnabled
        if localTrack !== call.media.localVideo {
            localTrack?.remove(preview)
            localTrack = call.media.localVideo
            localTrack?.add(preview)
        }
        if remoteTrack !== call.media.remoteVideo {
            remoteTrack?.remove(video)
            remoteTrack = call.media.remoteVideo
            remoteTrack?.add(video)
        }
        preview.transform = CGAffineTransform(scaleX: call.media.front ? -1 : 1, y: 1)
        video.isHidden = remoteTrack == nil
        view.setNeedsLayout()
    }

    func ended(_ message: String) {
        finished = true
        timer?.invalidate()
        remoteTrack?.remove(video)
        localTrack?.remove(preview)
        video.isHidden = true
        preview.isHidden = true
        state.text = message
        actions.isHidden = true
        controls.isHidden = true
        code.isHidden = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in self?.dismiss(animated: true) }
    }
}
