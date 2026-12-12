import AVFoundation

// Tiny synth so the project needs no audio assets. Short FM-ish chirps for
// fire / hit / reload / tag. All failures are non-fatal.
final class BlasterAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    private var ready = false
    private var attached = false

    func start() {
        if !ready { startEngine() }
    }

    private func startEngine() {
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0.65
            attached = true
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
            try engine.start()
            player.play()
            ready = true
        } catch {
            ready = false
        }
    }

    func shot() { tone(start: 640, end: 130, duration: 0.09, gain: 0.45) }
    func hit() { tone(start: 900, end: 1350, duration: 0.06, gain: 0.32) }
    func dry() { tone(start: 170, end: 110, duration: 0.05, gain: 0.22) }
    func reload() { tone(start: 300, end: 540, duration: 0.12, gain: 0.22) }
    func tag() { tone(start: 1300, end: 700, duration: 0.14, gain: 0.36) }

    private func tone(start: Double, end: Double, duration: Double, gain: Float) {
        self.start()
        guard ready else { return }
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(frames)
        for i in 0..<count {
            let t = Double(i) / format.sampleRate
            let progress = min(1, t / duration)
            let freq = start + (end - start) * progress
            let envelope = (1.0 - progress) * (1.0 - progress)
            channel[i] = Float(sin(2.0 * Double.pi * freq * t) * envelope) * gain
        }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }
}
