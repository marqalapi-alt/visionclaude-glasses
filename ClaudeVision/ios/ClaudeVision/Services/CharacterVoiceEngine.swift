import AVFoundation
import Foundation

/// A single, cancellable rendering pass. This graph only plays audio; the
/// existing microphone engine owns capture and the app owns the audio session.
@MainActor
final class CharacterVoiceEngine {
    enum Result { case finished, unavailable, interrupted }

    private let synthesizer = AVSpeechSynthesizer()
    private let graph = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let profile: VoiceProfile
    private var completion: ((Result) -> Void)?
    private var routeObserver: NSObjectProtocol?
    private var watchdog: DispatchWorkItem?
    private var pending = 0
    private var volume: Float = 1
    private var started = false
    private var ended = false
    private var sampleRate: Double?

    init(profile: VoiceProfile) {
        self.profile = profile
    }

    func play(_ utterance: AVSpeechUtterance, completion: @escaping (Result) -> Void) {
        self.completion = completion
        // Apply gain once on the playback node, independent of the voice's PCM renderer.
        volume = utterance.volume
        utterance.volume = 1
        armTimeout(after: 4)
        synthesizer.write(utterance) { [weak self] buffer in
            // Copy callback-owned PCM before crossing queues. Do no work on the mic tap.
            let chunk = Chunk(buffer)
            DispatchQueue.main.async { [weak self] in self?.receive(chunk) }
        }
    }

    private enum Chunk {
        case audio(AVAudioPCMBuffer), end, unsupported

        init(_ buffer: AVAudioBuffer) {
            guard let source = buffer as? AVAudioPCMBuffer else { self = .unsupported; return }
            let frames = source.frameLength
            guard frames > 1 else { self = .end; return }
            let rate = source.format.sampleRate
            guard source.format.channelCount == 1, (8000...96000).contains(rate),
                  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  let output = copy.floatChannelData?[0] else { self = .unsupported; return }
            copy.frameLength = frames
            if let samples = source.floatChannelData?[0] {
                output.update(from: samples, count: Int(frames))
            } else if let samples = source.int16ChannelData?[0] {
                for i in 0..<Int(frames) { output[i] = Float(samples[i]) / 32768 }
            } else {
                self = .unsupported
                return
            }
            self = .audio(copy)
        }
    }

    private func receive(_ chunk: Chunk) {
        guard completion != nil, !ended else { return }
        switch chunk {
        case .unsupported:
            fail()
        case .end:
            ended = true
            if !started { fail() } else { finishIfDrained() }
        case .audio(let buffer):
            if !started {
                do { try prepare(format: buffer.format) }
                catch { fail(); return }
            }
            guard graph.isRunning, sampleRate == buffer.format.sampleRate else { fail(); return }
            pending += 1
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.completion != nil else { return }
                    self.pending -= 1
                    self.armTimeout(after: 12)
                    self.finishIfDrained()
                }
            }
            if !started {
                player.volume = volume
                player.play()
                started = true
            }
            armTimeout(after: 12 + Double(buffer.frameLength) / buffer.format.sampleRate)
        }
    }

    private func prepare(format: AVAudioFormat) throws {
        let hardware = graph.outputNode.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw NSError(domain: "CharacterVoiceEngine", code: 1)
        }
        sampleRate = format.sampleRate
        let robotic = profile == .robotic
        let eq = AVAudioUnitEQ(numberOfBands: 3)
        eq.globalGain = robotic ? -3.5 : -2
        // Warm low mids, cut boxiness, retain consonants over narrow Bluetooth routes.
        let bands: [(Float, Float, Float)] = robotic
            ? [(165, 1.1, 3.2), (470, 0.9, -2.3), (2550, 0.8, 2.5)]
            : [(205, 1.2, 1.6), (540, 1.0, -1.3), (2850, 1.1, 1.8)]
        for (band, values) in zip(eq.bands, bands) {
            band.filterType = .parametric
            band.frequency = values.0
            band.bandwidth = values.1
            band.gain = values.2
            band.bypass = false
        }

        graph.attach(player)
        graph.attach(eq)
        graph.connect(player, to: eq, format: format)
        if robotic {
            // A short, filtered feedback path creates a comb resonance. Keep
            // most of the signal dry to preserve intelligibility.
            let metal = AVAudioUnitDelay()
            metal.delayTime = 0.011
            metal.feedback = 36
            metal.lowPassCutoff = 3600
            metal.wetDryMix = 22
            graph.attach(metal)
            graph.connect(eq, to: metal, format: format)
            graph.connect(metal, to: graph.mainMixerNode, format: format)
        } else {
            graph.connect(eq, to: graph.mainMixerNode, format: format)
        }
        try graph.start()
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: graph, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.fail() }
        }
    }

    private func finishIfDrained() {
        guard ended, pending == 0 else { return }
        // Keep recognition paused through the last echoes, including on HFP.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            self?.finish(.finished)
        }
    }

    private func armTimeout(after seconds: TimeInterval) {
        watchdog?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.fail() }
        watchdog = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    private func fail() {
        // Never speak an already audible answer a second time on a route change.
        finish(started ? .interrupted : .unavailable)
    }

    private func finish(_ result: Result) {
        guard let callback = completion else { return }
        stop()
        callback(result)
    }

    func stop() {
        completion = nil
        watchdog?.cancel()
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        synthesizer.stopSpeaking(at: .immediate)
        if started { player.stop() }
        graph.stop()
    }
}
