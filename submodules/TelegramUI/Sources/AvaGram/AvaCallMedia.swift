import AVFoundation
import Foundation
import LiveKitWebRTC

/// Each connection terminates on the two devices. ICE is restricted to the approved TURN service.
final class AvaCallMedia: NSObject, LKRTCPeerConnectionDelegate {
    private static let factory: LKRTCPeerConnectionFactory = {
        _ = LKRTCInitializeSSL()
        return LKRTCPeerConnectionFactory(encoderFactory: LKRTCDefaultVideoEncoderFactory(),
                                          decoderFactory: LKRTCDefaultVideoDecoderFactory())
    }()
    private static let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    private var connection: LKRTCPeerConnection?
    private var microphone: LKRTCAudioTrack?
    private var camera: LKRTCCameraVideoCapturer?
    private(set) var localVideo: LKRTCVideoTrack?
    private(set) var remoteVideo: LKRTCVideoTrack?
    private(set) var front = true
    private var waitingForGathering: String?
    private var connectionGeneration = 0
    var descriptionReady: ((String, String) -> Void)?
    var connected: (() -> Void)?
    var videoChanged: (() -> Void)?
    var failed: ((String) -> Void)?

    static func prepareAudio() throws {
        let session = LKRTCAudioSession.sharedInstance()
        session.useManualAudio = true
        session.isAudioEnabled = false
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
    }

    static func activate(_ audio: AVAudioSession) {
        let session = LKRTCAudioSession.sharedInstance()
        session.audioSessionDidActivate(audio)
        session.isAudioEnabled = true
    }

    static func deactivate(_ audio: AVAudioSession) {
        let session = LKRTCAudioSession.sharedInstance()
        session.isAudioEnabled = false
        session.audioSessionDidDeactivate(audio)
    }

    func begin(turn: AvaWire.Relay, video: Bool, caller: Bool) {
        guard connection == nil && turn.valid else { fail(); return }
        let configuration = LKRTCConfiguration()
        configuration.iceTransportPolicy = .relay
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceServers = [LKRTCIceServer(urlStrings: turn.urls, username: turn.username, credential: turn.credential)]
        let factory = Self.factory
        guard let pc = factory.peerConnection(with: configuration, constraints: Self.constraints, delegate: self) else {
            fail(); return
        }
        connection = pc
        let mic = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "ava-audio")
        mic.isEnabled = false
        microphone = mic
        guard pc.add(mic, streamIds: ["ava-stream"]) != nil else { fail(); return }
        if video {
            let source = factory.videoSource()
            let track = factory.videoTrack(with: source, trackId: "ava-video")
            localVideo = track
            guard pc.add(track, streamIds: ["ava-stream"]) != nil else { fail(); return }
            camera = LKRTCCameraVideoCapturer(delegate: source)
            startCamera(front: true)
            videoChanged?()
        }
        if caller { generate(offer: true) }
    }

    private func startCamera(front: Bool) {
        guard let camera else { return }
        let devices = LKRTCCameraVideoCapturer.captureDevices()
        guard let device = devices.first(where: { $0.position == (front ? .front : .back) }) ?? devices.first else {
            failed?("Не найдена камера для видеозвонка."); return
        }
        let formats = LKRTCCameraVideoCapturer.supportedFormats(for: device)
        func distance(_ format: AVCaptureDevice.Format) -> Int {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let formatDelta = CMFormatDescriptionGetMediaSubType(format.formatDescription) == camera.preferredOutputPixelFormat() ? 0 : 1
            return abs(Int(dimensions.width) - 960) + abs(Int(dimensions.height) - 540) + formatDelta
        }
        guard let format = formats.min(by: { distance($0) < distance($1) }) else { fail(); return }
        let fps = max(1, min(24, Int(format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 24)))
        self.front = device.position == .front
        camera.startCapture(with: device, format: format, fps: fps) { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.failed?("Камера недоступна.") } }
        }
    }

    func switchCamera() {
        guard let camera else { return }
        camera.stopCapture { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.connection != nil else { return }
                self.startCamera(front: !self.front)
                self.videoChanged?()
            }
        }
    }

    func setMuted(_ muted: Bool) { microphone?.isEnabled = !muted }
    func setCamera(_ enabled: Bool) {
        guard localVideo?.isEnabled != enabled else { return }
        localVideo?.isEnabled = enabled
        if enabled { startCamera(front: front) } else { camera?.stopCapture() }
        videoChanged?()
    }

    /// The caller verifies the signed message before this method. A description never goes to the RTC stack unverified.
    func receive(kind: String, sdp: String) {
        guard let connection, sdp.utf8.count <= 65_536, sdp.contains("a=fingerprint:"), sdp.contains(" typ relay ") else {
            fail(); return
        }
        let remote = LKRTCSessionDescription(type: kind == "offer" ? .offer : .answer, sdp: sdp)
        connection.setRemoteDescription(remote) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.connection != nil else { return }
                if error != nil { self.fail() } else if kind == "offer" { self.generate(offer: false) }
            }
        }
    }

    private func generate(offer: Bool) {
        guard let connection else { return }
        let completion: (LKRTCSessionDescription?, Error?) -> Void = { [weak self] description, error in
            DispatchQueue.main.async {
                guard let self, let pc = self.connection else { return }
                guard let description, error == nil else { self.fail(); return }
                pc.setLocalDescription(description) { [weak self] error in
                    DispatchQueue.main.async {
                        guard let self, self.connection != nil else { return }
                        guard error == nil else { self.fail(); return }
                        self.waitingForGathering = offer ? "offer" : "answer"
                        if self.connection?.iceGatheringState == .complete { self.publish() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.publish() }
                    }
                }
            }
        }
        if offer { connection.offer(for: Self.constraints, completionHandler: completion) }
        else { connection.answer(for: Self.constraints, completionHandler: completion) }
    }

    private func publish() {
        guard let kind = waitingForGathering, let connection else { return }
        waitingForGathering = nil
        guard let sdp = connection.localDescription?.sdp, sdp.contains("a=fingerprint:"), sdp.contains(" typ relay "),
              !sdp.contains(" typ host "), !sdp.contains(" typ srflx "), sdp.utf8.count <= 65_536 else {
            failed?("Сеть не пропускает соединение с сервером звонков."); return
        }
        descriptionReady?(kind, sdp)
    }

    func close() {
        descriptionReady = nil
        videoChanged = nil
        failed = nil
        connected = nil
        waitingForGathering = nil
        camera?.stopCapture()
        camera = nil
        microphone?.isEnabled = false
        localVideo?.isEnabled = false
        connection?.delegate = nil
        connection?.close()
        connection = nil
        microphone = nil
        remoteVideo = nil
        localVideo = nil
    }

    private func fail() { failed?("Не удалось установить защищённое соединение.") }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
        if newState == .complete { DispatchQueue.main.async { [weak self] in self?.publish() } }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connection != nil else { return }
            self.connectionGeneration += 1
            let generation = self.connectionGeneration
            switch newState {
            case .connected: self.connected?()
            case .failed, .closed: self.fail()
            case .disconnected:
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    if let self, self.connectionGeneration == generation { self.fail() }
                }
            default: break
            }
        }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams: [LKRTCMediaStream]) {
        guard let video = rtpReceiver.track as? LKRTCVideoTrack else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connection != nil else { return }
            self.remoteVideo = video
            self.videoChanged?()
        }
    }
}
