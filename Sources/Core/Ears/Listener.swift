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
    /// Hears from the voice whether someone is done.
    public var turn: TurnModel?
    /// How likely the words so far are complete, from 0 to 1.
    public var finished: (@Sendable (String) async -> Double?)?
    /// Asked when someone goes on right after their sentence counted as over. True if nothing had been done with it yet.
    public var takeBack: (@Sendable () async -> Bool)?
    /// Every sample that is listened to, for recording a session.
    public var tape: (@Sendable ([Float]) -> Void)?
    /// What was decided at each pause and why.
    public var note: (@Sendable (String, [String: Any]) -> Void)?
    /// Recorded audio can run faster than real time. Answers then count from the moment they would have arrived.
    public var replaying = false

    /// Recognition starts this early in the pause, so the text is ready when the pause is long enough.
    static let headStart = 0.10
    /// Someone who goes on within this time was cut off, so it's still the same request.
    static let resume = 2.0

    /// Everything known about one pause, filled in from other threads.
    private final class Pause: @unchecked Sendable {
        struct Known { var text: String?, tone: Double?, sense: Double?, asking = true, error: String? }
        let at: Double, began = Date()
        var work: Task<Void, Never>?, voice: Task<Void, Never>?
        private let lock = NSLock()
        private var now = Known(), arrived: [(Double, @Sendable (inout Known) -> Void)] = []
        init(at: Double) { self.at = at }
        func set(_ f: @escaping @Sendable (inout Known) -> Void) { let t = Date().timeIntervalSince(began); lock.withLock { f(&now); arrived.append((t, f)) } }
        var known: Known { lock.withLock { now } }
        /// What would have been known this long after the pause began.
        func known(after t: Double) -> Known { lock.withLock { var k = Known(); for (at, f) in arrived where at <= t { f(&k) }; return k } }
        func cancel() { work?.cancel(); voice?.cancel() }
    }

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
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [emit, tape] buffer, _ in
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
            tape?(samples)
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

    /// Also used by the tests and by replays, which feed recorded audio through the same path.
    /// The voice model decides when speech starts. Loudness, measured every 20 ms, finds a pause sooner than it can.
    /// In a noisy room, where it never gets quiet, the voice model finds the pause as well.
    public func run(_ stream: AsyncStream<[Float]>) async {
        var pending: [Float] = [], speech: [Float] = [], before: [Float] = [], frame: [Float] = []
        var state = VadStreamState.initial()
        var talking = false, peak: Float = 0, clock = 0.0
        // Seconds since the last loud moment, since the voice model heard an end, and since a noise broke into the quiet.
        var quiet = 0.0, over: Double?, noise = 0.0
        var pause: Pause?
        // The beginning of a very long request, already written down.
        var said = ""
        // The sentence that just counted as over, in case it goes on.
        var last: (audio: [Float], said: String, text: String, at: Double)?, since: [Float] = []
        var senses: [String: Double] = [:]
        let config = VadSegmentationConfig(minSpeechDuration: 0.12, minSilenceDuration: 0.5, speechPadding: 0.1)

        func forget() { pause?.cancel(); pause = nil }
        func measure(_ samples: [Float]) {
            frame += samples
            while frame.count >= 320 {
                let rms = (frame.prefix(320).reduce(0) { $0 + $1 * $1 } / 320).squareRoot()
                frame.removeFirst(320)
                peak = max(peak * 0.9995, rms)
                if rms < peak * 0.08 { quiet += 0.02; if quiet >= 0.1 { noise = 0 } } else {
                    quiet = 0
                    noise += 0.02
                    // Once the voice model is sure it's silent, a noise alone doesn't start the pause again.
                    if over == nil { forget() }
                }
            }
        }
        func consider() {
            let p = Pause(at: clock), clip = speech, start = said, known = senses
            pause = p
            emit(.pausing)
            p.work = Task { [recognizer, language, emit, finished] in
                do {
                    let part = try await recognizer.transcribe(clip, language: language)
                    guard !Task.isCancelled else { return }
                    let text = start.isEmpty ? part : Self.meansSomething(part) ? start + " " + part : start
                    p.set { $0.text = text }
                    guard Self.meansSomething(text) else { return p.set { $0.asking = false } }
                    if let s = known[text] { p.set { $0.sense = s; $0.asking = false }; return emit(.maybe(text)) }
                    async let answer = finished?(text)
                    emit(.maybe(text))
                    let s = await answer
                    p.set { $0.sense = s ?? nil; $0.asking = false }
                } catch { p.set { $0.error = error.localizedDescription; $0.asking = false } }
            }
        }
        func finish(_ k: Pause.Known, waited: Double) {
            let text = k.text ?? ""
            var info: [String: Any] = ["text": text, "waited": (waited * 100).rounded() / 100]
            if let v = k.tone { info["tone"] = (v * 1000).rounded() / 1000 }
            if let v = k.sense { info["sense"] = (v * 1000).rounded() / 1000 }
            note?("turn", info)
            if let e = k.error { emit(.failed("Speech recognition failed: \(e)")) }
            else if !Self.meansSomething(text) { emit(.nothing) }
            else { emit(.heard(text, ms: Int(waited * 1000))); last = (speech, said, text, clock) }
            talking = false
            speech = []; before = []; since = []; said = ""; quiet = 0; peak = 0; over = nil; noise = 0
            forget()
            state = VadStreamState.initial()
        }

        for await samples in stream {
            if Task.isCancelled { return forget() }
            pending += samples
            clock += Double(samples.count) / 16_000
            if let o = over { over = o + Double(samples.count) / 16_000 }
            if talking { speech += samples; measure(samples) } else {
                before = Array((before + samples).suffix(12_000))
                if last != nil { since += samples }
            }
            while pending.count >= VadManager.chunkSize {
                let chunk = Array(pending.prefix(VadManager.chunkSize))
                pending.removeFirst(VadManager.chunkSize)
                guard let r = try? await vad.processStreamingChunk(chunk, state: state, config: config) else { continue }
                state = r.state
                if r.event?.isStart == true {
                    if talking { if over != nil { over = nil; forget() }; continue }
                    talking = true
                    speech = before
                    frame = []; quiet = 0; peak = 0; noise = 0
                    if let l = last, clock - l.at < Self.resume {
                        let same = await takeBack?() ?? false
                        note?("resumed", ["after": ((clock - l.at) * 100).rounded() / 100, "takenBack": same, "text": l.text])
                        if same { speech = l.audio + since; said = l.said }
                    }
                    last = nil; since = []
                    measure(Array(before.suffix(VadManager.chunkSize)))
                    quiet = 0
                    emit(.speaking)
                } else if r.event?.isEnd == true, talking { over = max(config.minSilenceDuration, quiet) }
            }
            if let l = last, !talking, clock - l.at >= Self.resume { last = nil; since = [] }
            guard talking else { continue }
            let silence = max(quiet, over ?? 0)
            if silence >= Self.headStart, pause == nil { consider() }
            guard let p = pause else {
                // Half a minute without a single pause. Write it down and go on listening.
                if speech.count > 16_000 * 32 {
                    let part = (try? await recognizer.transcribe(speech, language: language)) ?? ""
                    said = said.isEmpty ? part : said + " " + part
                    speech = []
                }
                continue
            }
            if silence >= 0.2, p.voice == nil, let turn {
                let clip = Array(speech.suffix(128_000))
                p.voice = Task { let v = turn.finished(clip); p.set { $0.tone = v } }
            }
            // Shorter gaps than this never end a sentence, so a replay needn't wait for what they mean.
            if replaying { if silence < 0.4 { continue }; await p.work?.value; await p.voice?.value }
            let k = replaying ? p.known(after: clock - p.at) : p.known
            if let t = k.text, let s = k.sense { senses[t] = s }
            if k.error != nil { finish(k, waited: silence); continue }
            guard let text = k.text else { continue }
            let needed = !Self.meansSomething(text) ? 0.6 : k.asking && silence < Turn.patience(tone: k.tone) ? Turn.patience(tone: k.tone) : k.asking && (k.tone ?? 0) >= 0.95 ? 0.7 : Turn.wait(tone: k.tone, sense: k.sense)
            // A sound that just broke the silence may be the first word of what comes next. The voice model needs a moment to tell.
            if silence >= needed, noise == 0 || noise > 0.4 { finish(k, waited: silence); continue }
            // The recognizer takes 35 s at once. In a longer request, what's complete so far is kept as text.
            if speech.count > 16_000 * 22, silence >= 0.3 { said = text; speech = Array(speech.suffix(3_200)) }
        }
        guard talking, !Task.isCancelled else { return forget() }
        if pause == nil { consider() }
        await pause?.work?.value
        if let k = pause?.known, !Task.isCancelled { finish(k, waited: quiet) }
    }
}
