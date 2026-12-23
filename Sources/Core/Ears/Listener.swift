import AVFoundation
import FluidAudio

public enum ListenEvent: Sendable {
    case level(Float)
    case speaking
    /// A first pause. The sentence may be over.
    case pausing
    /// What was said up to that pause. `heard` follows if it really was the end.
    case maybe(String)
    case heard(String, ms: Int)
    case nothing
    case failed(String)
}

/// Microphone → voice detection → transcript, all on this Mac.
public final class Listener: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let recognizer: Recognizer
    private let vad: VadManager
    private let emit: @Sendable (ListenEvent) -> Void
    private var feed: AsyncStream<[Float]>.Continuation?
    private var task: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    public var language: String?

    /// Quiet time that ends a sentence. Someone who keeps talking simply adds to the running task.
    public static let endOfSpeech = 0.45
    /// Recognition starts this early in the pause, so the text is ready when the pause is long enough.
    static let headStart = 0.10

    static func meansSomething(_ t: String) -> Bool { t.filter { $0.isLetter || $0.isNumber }.count >= 2 }

    public init(recognizer: Recognizer, emit: @escaping @Sendable (ListenEvent) -> Void) async throws {
        self.recognizer = recognizer
        self.emit = emit
        vad = try await VadManager(config: VadConfig(defaultThreshold: 0.55))
    }

    public func start() throws {
        stop()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ToolError("No microphone is available.") }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else { throw ToolError("This microphone's format isn't supported.") }
        let (stream, c) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(400))
        feed = c
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [emit] buffer, _ in
            let cap = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / format.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
            var used = false
            converter.convert(to: out, error: nil) { _, status in
                if used { status.pointee = .noDataNow; return nil }
                used = true
                status.pointee = .haveData
                return buffer
            }
            guard out.frameLength > 0, let p = out.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
            let power = samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)
            emit(.level(min(1, max(0, (10 * log10(power + 1e-9) + 55) / 45))))
            c.yield(samples)
        }
        task = Task { [weak self] in await self?.run(stream) }
        engine.prepare()
        try engine.start()
        // Plugging in headphones restarts the audio hardware.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.feed != nil else { return }
            do { try self.start() } catch { self.emit(.failed(error.localizedDescription)) }
        }
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        feed?.finish()
        feed = nil
        task?.cancel()
        task = nil
    }

    /// Also used by the tests, which feed recorded audio through the same path.
    /// The voice model decides when speech starts. Loudness, measured every 20 ms, finds the end sooner than it can.
    /// In a noisy room, where it never gets quiet, the voice model decides the end as well.
    public func run(_ stream: AsyncStream<[Float]>) async {
        var pending: [Float] = [], speech: [Float] = [], before: [Float] = [], frame: [Float] = []
        var state = VadStreamState.initial()
        var talking = false, peak: Float = 0, quiet = 0.0
        var early: (task: Task<String, Error>, count: Int)?
        let config = VadSegmentationConfig(minSpeechDuration: 0.12, minSilenceDuration: 0.5, speechPadding: 0.1)

        func measure(_ samples: [Float]) {
            frame += samples
            while frame.count >= 320 {
                let rms = (frame.prefix(320).reduce(0) { $0 + $1 * $1 } / 320).squareRoot()
                frame.removeFirst(320)
                peak = max(peak * 0.9995, rms)
                if rms < peak * 0.08 { quiet += 0.02 } else { quiet = 0; early?.task.cancel(); early = nil }
            }
        }
        func recognize(_ clip: [Float], early: Bool = false) -> Task<String, Error> {
            Task { [recognizer, language, emit] in
                let text = try await recognizer.transcribe(clip, language: language)
                if early, !Task.isCancelled, Self.meansSomething(text) { emit(.maybe(text)) }
                return text
            }
        }
        func finish() async {
            let t = Date()
            let work = early?.task ?? recognize(speech)
            talking = false
            speech = []; before = []; early = nil; quiet = 0; peak = 0
            state = VadStreamState.initial()
            do {
                let text = try await work.value
                if !Self.meansSomething(text) { emit(.nothing) } else { emit(.heard(text, ms: Int(Date().timeIntervalSince(t) * 1000))) }
            } catch { emit(.failed("Speech recognition failed: \(error.localizedDescription)")) }
        }

        for await samples in stream {
            pending += samples
            if talking { speech += samples; measure(samples) } else { before = Array((before + samples).suffix(12_000)) }
            while pending.count >= VadManager.chunkSize {
                let chunk = Array(pending.prefix(VadManager.chunkSize))
                pending.removeFirst(VadManager.chunkSize)
                guard let r = try? await vad.processStreamingChunk(chunk, state: state, config: config) else { continue }
                state = r.state
                if r.event?.isStart == true, !talking {
                    talking = true
                    speech = before
                    frame = []; quiet = 0; peak = 0
                    measure(Array(before.suffix(VadManager.chunkSize)))
                    quiet = 0
                    emit(.speaking)
                } else if r.event?.isEnd == true, talking { await finish() }
            }
            guard talking else { continue }
            if quiet >= Self.headStart, early == nil { emit(.pausing); early = (recognize(speech, early: true), speech.count) }
            if quiet >= Self.endOfSpeech || speech.count > 16_000 * 30 { await finish() }
        }
        if talking, !Task.isCancelled { await finish() }
    }
}
