import AppKit
import Core

final class Parts: @unchecked Sendable {
    private var all: [String] = []
    func add(_ t: String) { all.append(t) }
    func take() -> String { defer { all = [] }; return all.joined(separator: " | ") }
}

final class ManagedClock: @unchecked Sendable {
    private var from = Date()
    func start() { from = Date() }
    var ms: Int { Int(Date().timeIntervalSince(from) * 1000) }
}

// `Screendive run "calculate 7 plus 5"` runs one request without the microphone. Used for testing.
let args = CommandLine.arguments
if args.count > 2, args[1] == "permission" { exit(Grant(rawValue: args[2])?.allowed == true ? 0 : 1) }
if args.count > 2, args[1] == "run" {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let hands = Computer()
    hands.allowShow = ProcessInfo.processInfo.environment["SCREENDIVE_BACKGROUND"] == nil
    hands.fence = ProcessInfo.processInfo.environment["SCREENDIVE_ONLY"].map { Set($0.components(separatedBy: ",")) }
    let log = Log(echo: true)
    let agent = Agent(hands: hands, config: .load(), log: log) { e in
        switch e {
        case .reply(let t): print("REPLY", t)
        case .failed(let t): print("FAILED", t)
        default: break
        }
    }
    Task {
        for said in args.dropFirst(2) { await agent.hear(said) }
        log.flush()
        exit(0)
    }
    app.run()
} else if args.count > 2, args[1] == "fetch" {
    // Downloads the speech model to a folder.
    Task {
        do { try await Recognizer.download(to: URL(fileURLWithPath: args[2])) { _ in }; print("done"); exit(0) } catch { print("error", error.localizedDescription); exit(1) }
    }
    dispatchMain()
} else if args.count > 2, args[1] == "bench" {
    // Scores the speech model that ships, on the same recordings as speech/bench.py.
    Task {
        do {
            let r = try await Recognizer(folder: URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENDIVE_MODELS"] ?? Recognizer.folder.path))
            // With LISTEN set, clips go through voice detection first, as they would from the microphone.
            let through = ProcessInfo.processInfo.environment["LISTEN"] != nil
            let parts = Parts()
            let l = through ? try await Listener(recognizer: r) { e in if case .heard(let t, _) = e { parts.add(t) } } : nil
            for list in args.dropFirst(2) {
                let base = URL(fileURLWithPath: list).deletingLastPathComponent().deletingLastPathComponent()
                for c in try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: list))) as? [[String: String]] ?? [] {
                    let s = try AudioFile.samples(base.appendingPathComponent(c["wav"]!))
                    let t = Date()
                    var text = ""
                    if let l {
                        let quiet = (0..<24_000).map { _ in Float.random(in: -0.0004...0.0004) }
                        let all = quiet + s + quiet
                        let (stream, c) = AsyncStream<[Float]>.makeStream()
                        for i in stride(from: 0, to: all.count, by: 1600) { c.yield(Array(all[i..<min(i + 1600, all.count)])) }
                        c.finish()
                        await l.run(stream)
                        text = parts.take()
                    } else { text = try await r.transcribe(s) }
                    let row: [String: Any] = ["set": (list as NSString).lastPathComponent, "ref": c["ref"]!, "hyp": text, "ms": Int(Date().timeIntervalSince(t) * 1000)]
                    print(String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self))
                }
            }
            exit(0)
        } catch { print("error", error); exit(1) }
    }
    dispatchMain()
} else if args.count > 2, args[1] == "hear" {
    // Plays recordings into the real listening path at real speed, then lets the agent act on them.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let hands = Computer()
    hands.allowShow = false
    hands.fence = ProcessInfo.processInfo.environment["SCREENDIVE_ONLY"].map { Set($0.components(separatedBy: ",")) }
    let act = ProcessInfo.processInfo.environment["SCREENDIVE_ONLY"] != nil
    Task.detached {
        do {
            let ended = ManagedClock()
            let agent = Agent(hands: hands, config: .load(), log: Log(echo: true)) { e in
                if case .step(let t) = e { print("STEP +\(ended.ms) ms", t) }
                if case .reply(let t) = e { print("REPLY +\(ended.ms) ms", t) }
                if case .failed(let t) = e { print("FAILED", t) }
            }
            await agent.warm()
            let r = try await Recognizer(folder: URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENDIVE_MODELS"] ?? Recognizer.folder.path))
            let l = try await Listener(recognizer: r) { e in
                switch e {
                case .speaking: print("SPEAKING"); if act { Task { await agent.ready() } }
                case .pausing: if act { Task { await agent.readAhead() } }
                case .maybe(let t): print("MAYBE +\(ended.ms) ms", t); if act { Task { await agent.prepare(t) } }
                case .heard(let t, let ms): print("HEARD +\(ended.ms) ms (recognition \(ms) ms)", t); if act { Task { await agent.hear(t) } }
                case .nothing: print("NOTHING")
                case .failed(let t): print("FAILED", t)
                case .level: break
                }
            }
            let (stream, c) = AsyncStream<[Float]>.makeStream()
            let run = Task { await l.run(stream) }
            func play(_ s: [Float]) async { for i in stride(from: 0, to: s.count, by: 1600) { c.yield(Array(s[i..<min(i + 1600, s.count)])); try? await Task.sleep(nanoseconds: 100_000_000) } }
            for f in args.dropFirst(2) {
                await play([Float](repeating: 0.0002, count: 9_600))
                await play(try AudioFile.samples(URL(fileURLWithPath: f)))
                ended.start()
                await play((0..<24_000).map { _ in Float.random(in: -0.0006...0.0006) })
            }
            c.finish()
            _ = await run.value
            while await agent.busy { try await Task.sleep(nanoseconds: 50_000_000) }
            exit(0)
        } catch { print("error", error); exit(1) }
    }
    app.run()
} else if args.count > 2, args[1] == "preview" {
    _ = NSApplication.shared
    MainActor.assumeIsolated { Preview.write(to: URL(fileURLWithPath: args[2])) }
} else if args.count > 1, args[1] == "look" {
    _ = NSApplication.shared
    let hands = Computer()
    try hands.follow(args.count > 2 ? args[2] : nil)
    let t = Date()
    let v = try hands.look(image: args.contains("picture"), fresh: true)
    if let j = v.jpeg { print("picture", j.count, "bytes") }
    print(v.text)
    print("--", v.controls, "controls", v.text.count, "chars", Int(Date().timeIntervalSince(t) * 1000), "ms")
}
else {
    let app = NSApplication.shared
    let controller = MainActor.assumeIsolated { AppController() }
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    app.run()
}
