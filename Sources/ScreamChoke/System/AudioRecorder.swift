import AVFoundation
import Foundation

/// Captures microphone audio via `AVAudioEngine` and converts it cleanly to 16 kHz mono Float32 PCM
/// (the exact format required by `transcribe.cpp` and Silero VAD).
final class AudioRecorder {
    private static let targetSampleRate: Double = 16_000
    /// ~160 ms of 16 kHz mono audio per streaming chunk.
    private static let streamingChunkSamples: Int = 2_560
    /// Hard cap (5 minutes @ 16 kHz ≈ 19.2 MB) so a forgotten locked recording cannot exhaust RAM.
    /// `onLimitReached` fires when it's hit.
    private static let maxRecordingSamples: Int = 16_000 * 60 * 5

    private let engine = AVAudioEngine()
    private let engineLock = NSLock()
    private let bufferLock = NSLock()
    private let chunkQueue = DispatchQueue(label: "dev.scream-choke.audio.chunks", qos: .userInitiated)
    private let reconfigQueue = DispatchQueue(label: "dev.scream-choke.audio.reconfig", qos: .userInitiated)

    private var samples: [Float] = []
    private var pendingChunk: [Float] = []
    private var isRecording = false
    private var tapInstalled = false
    private var isAcceptingAudio = false
    private var activeGeneration: UInt64 = 0
    private var configObserver: NSObjectProtocol?
    private var reconfigWorkItem: DispatchWorkItem?

    private var _onAudioLevel: ((Float) -> Void)?
    private var _onAudioChunk: (([Float]) -> Void)?
    private var _onLimitReached: (() -> Void)?

    /// Called on the main queue with normalized RMS microphone level in `[0, 1]`.
    var onAudioLevel: ((Float) -> Void)? {
        get { bufferLock.withLock { _onAudioLevel } }
        set { bufferLock.withLock { _onAudioLevel = newValue } }
    }

    /// Called on a dedicated serial background queue with ~160 ms (2,560-sample) 16 kHz mono Float32 PCM chunks
    /// while recording for live streaming transcription.
    var onAudioChunk: (([Float]) -> Void)? {
        get { bufferLock.withLock { _onAudioChunk } }
        set { bufferLock.withLock { _onAudioChunk = newValue } }
    }

    /// Called once on the main queue when a recording reaches the 5 minute cap.
    var onLimitReached: (() -> Void)? {
        get { bufferLock.withLock { _onLimitReached } }
        set { bufferLock.withLock { _onLimitReached = newValue } }
    }

    deinit {
        stopIfNeeded()
    }

    func start() throws {
        engineLock.lock()
        defer { engineLock.unlock() }

        stopEngineLocked()

        let sessionGen: UInt64 = bufferLock.withLock {
            samples.removeAll(keepingCapacity: true)
            samples.reserveCapacity(Int(Self.targetSampleRate) * 30)
            pendingChunk.removeAll(keepingCapacity: true)
            pendingChunk.reserveCapacity(Self.streamingChunkSamples * 2)
            activeGeneration &+= 1
            isAcceptingAudio = true
            return activeGeneration
        }

        do {
            try configureAndStartEngineLocked(generation: sessionGen)
            isRecording = true
            installConfigChangeObserverLocked(generation: sessionGen)
        } catch {
            bufferLock.withLock {
                isAcceptingAudio = false
                activeGeneration &+= 1
            }
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            engine.stop()
            throw error
        }
    }

    func stop() -> [Float] {
        stopIfNeeded()
        return bufferLock.withLock {
            let out = samples
            samples.removeAll(keepingCapacity: true)
            pendingChunk.removeAll(keepingCapacity: true)
            return out
        }
    }

    func cancel() {
        stopIfNeeded()
        bufferLock.withLock {
            samples.removeAll(keepingCapacity: true)
            pendingChunk.removeAll(keepingCapacity: true)
        }
    }

    private func stopIfNeeded() {
        engineLock.lock()
        defer { engineLock.unlock() }
        stopEngineLocked()
    }

    private func stopEngineLocked() {
        reconfigWorkItem?.cancel()
        reconfigWorkItem = nil

        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }

        // Flip generation/accepting flag BEFORE removing tap so in-flight tap callbacks
        // bail immediately without ever contending on engineLock (prevents CoreAudio deadlock).
        bufferLock.withLock {
            isAcceptingAudio = false
            activeGeneration &+= 1
        }

        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if isRecording {
            engine.stop()
            isRecording = false
        }
    }

    private func configureAndStartEngineLocked(generation: UInt64) throws {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "scream-choke.AudioRecorder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No microphone input. Pick one in System Settings → Sound → Input. The headphone jack never made you do this."
            ])
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "scream-choke.AudioRecorder", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Couldn’t set up audio. Quit and reopen scream-choke."
            ])
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(domain: "scream-choke.AudioRecorder", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Couldn’t convert this mic’s audio. Try another input in Sound settings."
            ])
        }

        let ratio = Self.targetSampleRate / inputFormat.sampleRate
        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self, buffer.frameLength > 0 else { return }

            let outCapacity = AVAudioFrameCount(max(128, ceil(Double(buffer.frameLength) * ratio) + 64))
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            var error: NSError?
            var didSupplyInput = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if didSupplyInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didSupplyInput = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, error == nil, let chData = converted.floatChannelData?[0] else {
                return
            }
            let count = Int(converted.frameLength)
            guard count > 0 else { return }

            var sumSq: Float = 0
            let slice = UnsafeBufferPointer(start: chData, count: count)
            for s in slice { sumSq += s * s }
            let rms = sqrt(sumSq / Float(count))
            // Smooth perceptual normalization [0, 1]
            let level = min(1.0, max(0.0, rms * 7.5))

            var chunksToEmit: [[Float]] = []
            var levelCallback: ((Float) -> Void)?
            var chunkCallback: (([Float]) -> Void)?
            var limitCallback: (() -> Void)?

            let accepted: Bool = self.bufferLock.withLock {
                guard self.isAcceptingAudio, self.activeGeneration == generation else {
                    return false
                }
                let remaining = Self.maxRecordingSamples - self.samples.count
                if remaining > 0 {
                    let take = min(remaining, slice.count)
                    self.samples.append(contentsOf: slice.prefix(take))
                    if take == remaining { limitCallback = self._onLimitReached }
                }
                levelCallback = self._onAudioLevel
                chunkCallback = self._onAudioChunk

                if chunkCallback != nil, remaining > 0 {
                    let take = min(remaining, slice.count)
                    self.pendingChunk.append(contentsOf: slice.prefix(take))
                    while self.pendingChunk.count >= Self.streamingChunkSamples {
                        let chunk = Array(self.pendingChunk.prefix(Self.streamingChunkSamples))
                        self.pendingChunk.removeFirst(Self.streamingChunkSamples)
                        chunksToEmit.append(chunk)
                    }
                }
                return true
            }

            guard accepted else { return }

            if let chunkCallback, !chunksToEmit.isEmpty {
                for chunk in chunksToEmit {
                    self.chunkQueue.async { [weak self] in
                        guard let self, self.isGenerationActive(generation) else { return }
                        chunkCallback(chunk)
                    }
                }
            }

            if let limitCallback {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isGenerationActive(generation) else { return }
                    limitCallback()
                }
            }

            if let levelCallback {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isGenerationActive(generation) else { return }
                    levelCallback(level)
                }
            }
        }

        tapInstalled = true
        engine.prepare()
        try engine.start()
    }

    private func installConfigChangeObserverLocked(generation: UInt64) {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleReconfigure(generation: generation, attempt: 0)
        }
    }

    private func scheduleReconfigure(generation: UInt64, attempt: Int) {
        engineLock.lock()
        defer { engineLock.unlock() }

        guard isRecording else { return }
        reconfigWorkItem?.cancel()

        let delay: TimeInterval = attempt == 0 ? 0.08 : 0.15
        let item = DispatchWorkItem { [weak self] in
            self?.reconfigureIfRecording(generation: generation, attempt: attempt)
        }
        reconfigWorkItem = item
        reconfigQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func reconfigureIfRecording(generation: UInt64, attempt: Int) {
        engineLock.lock()
        guard isRecording, isGenerationActive(generation) else {
            engineLock.unlock()
            return
        }

        // Tear down stale tap/converter without discarding accumulated audio samples.
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        engine.reset()

        do {
            try configureAndStartEngineLocked(generation: generation)
            engineLock.unlock()
        } catch {
            engineLock.unlock()
            // Bluetooth/AirPods handoffs often leave hardware sampleRate == 0 briefly; retry a few times.
            if attempt < 4, isGenerationActive(generation) {
                scheduleReconfigure(generation: generation, attempt: attempt + 1)
            }
        }
    }

    private func isGenerationActive(_ generation: UInt64) -> Bool {
        bufferLock.withLock {
            isAcceptingAudio && activeGeneration == generation
        }
    }
}
