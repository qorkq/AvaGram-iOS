import AVFoundation
import Foundation
#if canImport(TelegramCore)
import TelegramCore
#endif

/// A local progress signal. It never owns the audio session or enters a WebRTC track.
final class AvaRingback {
    private var player: AVAudioPlayer?
    private lazy var loop = Self.makeWave(rules: .current)

    static func shouldPlay(outgoing: Bool, dialed: Bool, audioActive: Bool, connected: Bool, ending: Bool) -> Bool {
        outgoing && dialed && audioActive && !connected && !ending
    }

    func update(playing: Bool) {
        guard playing else {
            player?.stop()
            player = nil
            return
        }
        guard player?.isPlaying != true else { return }
        guard let next = try? AVAudioPlayer(data: loop) else { return }
        next.numberOfLoops = -1
        if next.play() { player = next }
    }

    /// Two soft pulses, 320 ms and 520 ms, with a bounded silence between pairs.
    /// PCM is generated once so playback needs no timers, downloads or app resources.
    static func makeWave(cycles: Int = 1, rules: AvaLiveRules = .builtIn) -> Data {
        precondition((1 ... 8).contains(cycles))
        let rate = 16_000
        let cycle = (1_000 + rules[.ringbackPauseMillis]) * rate / 1_000
        let frequency = [425.0, 392.0, 460.0][rules[.ringbackTone]]
        let bytes = cycle * cycles * 2
        var data = Data(capacity: 44 + bytes)
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func write<T: FixedWidthInteger>(_ value: T) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        text("RIFF")
        write(UInt32(36 + bytes))
        text("WAVEfmt ")
        write(UInt32(16))
        write(UInt16(1))
        write(UInt16(1))
        write(UInt32(rate))
        write(UInt32(rate * 2))
        write(UInt16(2))
        write(UInt16(16))
        text("data")
        write(UInt32(bytes))

        var samples = [Int16](repeating: 0, count: cycle)
        let ramp = rate * 24 / 1_000
        func pulse(start: Int, duration: Int) {
            let first = rate * start / 1_000
            let count = rate * duration / 1_000
            for index in 0 ..< count {
                let edge = min(ramp, min(index, count - 1 - index))
                let envelope = 0.5 - 0.5 * cos(Double.pi * Double(edge) / Double(ramp))
                let phase = 2.0 * Double.pi * Double(index) / Double(rate)
                let tone = 0.145 * sin(frequency * phase) + 0.035 * sin((frequency + 50) * phase)
                samples[first + index] = Int16((tone * envelope * Double(Int16.max)).rounded()).littleEndian
            }
        }
        pulse(start: 0, duration: 320)
        pulse(start: 480, duration: 520)
        samples.withUnsafeBytes { pcm in
            for _ in 0 ..< cycles { data.append(contentsOf: pcm) }
        }
        return data
    }
}
