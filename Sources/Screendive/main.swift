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
        await agent.finishLearning()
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
            l?.replaying = true
            l?.turn = TurnModel.isDownloaded ? try TurnModel() : nil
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
} else if args.count > 1, args[1] == "review" {
    // What happened in recorded sessions, as text. Without a name it takes the latest one, `all` lists every session.
    let all = Session.all()
    if args.contains("all") { for u in all { let s = Session(u), m = s.moments; print(s.name, "·", s.summary["title"] ?? "", m.isEmpty ? "" : "· " + m.map(\.kind).joined(separator: ", ")) } }
    else if args.count > 2 { for a in args.dropFirst(2) { print(Session(a.contains("/") ? URL(fileURLWithPath: a) : Recorder.folder.appendingPathComponent(a)).story, "\n") } }
    else if let u = all.first { print(Session(u).story) } else { print("No sessions recorded yet.") }
} else if args.count > 1, args[1] == "replay" {
    // Plays recorded voices through today's listening code, faster than real time. Nothing is clicked.
    // Takes session names, audio files, or everything recorded so far.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let agent = Agent(hands: Computer(), config: .load(), log: Log()) { _ in }
    Task.detached {
        do {
            let r = try await Recognizer()
            if !TurnModel.isDownloaded { try await TurnModel.download() }
            let turn = try TurnModel()
            let given = args.dropFirst(2).map { $0.contains("/") ? URL(fileURLWithPath: $0) : Recorder.folder.appendingPathComponent($0) }
            var total = (sentences: 0, cut: 0, waited: 0.0), was = (sentences: 0, cut: 0, waited: 0.0)
            for u in given.isEmpty ? Array(Session.all().reversed()) : Array(given) {
                let s = u.pathExtension == "wav" ? nil : Session(u)
                let now = try await Replay.hear(AudioFile.samples(s?.voice ?? u), r, turn) { await agent.finished($0) }
                if ProcessInfo.processInfo.environment["SCREENDIVE_JSON"] != nil {
                    let o: [String: Any] = ["file": u.path, "turns": now.map { ["text": $0.text, "at": $0.at, "waited": $0.waited, "wentOn": $0.wentOn as Any? ?? NSNull()] as [String: Any] }]
                    print(String(decoding: try JSONSerialization.data(withJSONObject: o, options: .withoutEscapingSlashes), as: UTF8.self))
                    continue
                }
                print("\n" + u.lastPathComponent)
                func show(_ title: String, _ t: [Replay.Turn], _ sum: inout (sentences: Int, cut: Int, waited: Double)) {
                    print("  " + title)
                    for x in t { print(String(format: "    %6.1f s  waited %.2f s  ", x.at, x.waited) + x.text + (x.wentOn.map { "   ← cut off, went on after \($0) s" } ?? "")) }
                    sum.sentences += t.count; sum.cut += t.filter { $0.wentOn != nil }.count; sum.waited += t.reduce(0) { $0 + $1.waited }
                }
                if let s { show("then", Replay.recorded(s), &was) }
                show("now", now, &total)
            }
            func line(_ n: String, _ s: (sentences: Int, cut: Int, waited: Double)) { if s.sentences > 0 { print(String(format: "%@  %d sentences, %d cut off, %.2f s wait on average", n, s.sentences, s.cut, s.waited / Double(s.sentences))) } }
            print(""); line("then", was); line("now ", total)
            exit(0)
        } catch { print("error", error.localizedDescription); exit(1) }
    }
    app.run()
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
            let log = Log(echo: true)
            let agent = Agent(hands: hands, config: .load(), log: log) { e in
                if case .step(let t) = e { print("STEP +\(ended.ms) ms", t) }
                if case .reply(let t) = e { print("REPLY +\(ended.ms) ms", t) }
                if case .failed(let t) = e { print("FAILED", t) }
            }
            await agent.warm()
            let r = try await Recognizer(folder: URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENDIVE_MODELS"] ?? Recognizer.folder.path))
            let l = try await Listener(recognizer: r) { e in
                switch e {
                case .speaking: print("SPEAKING"); log.write("speaking"); if act { Task { await agent.ready() } }
                case .pausing: if act { Task { await agent.readAhead() } }
                case .maybe(let t): print("MAYBE +\(ended.ms) ms", t); if act { Task { await agent.prepare(t) } }
                case .heard(let t, let ms): print("HEARD +\(ended.ms) ms (recognition \(ms) ms)", t); if act { Task { await agent.hear(t) } }
                case .nothing: print("NOTHING"); if act { Task { await agent.goOn() } }
                case .failed(let t): print("FAILED", t)
                case .level: break
                }
            }
            l.turn = TurnModel.isDownloaded ? try TurnModel() : nil
            l.finished = { await agent.finished($0) }
            l.takeBack = { act ? await agent.takeBack() : false }
            l.note = { print($0.uppercased(), $1.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) }
            // With SCREENDIVE_SESSIONS set, the run is recorded like a real session.
            let recorder = ProcessInfo.processInfo.environment["SCREENDIVE_SESSIONS"] != nil ? try Recorder() : nil
            if let recorder { log.recorder = recorder; await recorder.startFilm(); l.note = { log.write($0, $1) } }
            let (stream, c) = AsyncStream<[Float]>.makeStream()
            let run = Task { await l.run(stream) }
            func play(_ s: [Float]) async { for i in stride(from: 0, to: s.count, by: 1600) { let part = Array(s[i..<min(i + 1600, s.count)]); recorder?.hear(part); c.yield(part); try? await Task.sleep(nanoseconds: 100_000_000) } }
            for f in args.dropFirst(2) {
                await play([Float](repeating: 0.0002, count: 9_600))
                await play(try AudioFile.samples(URL(fileURLWithPath: f)))
                ended.start()
                await play((0..<24_000).map { _ in Float.random(in: -0.0006...0.0006) })
            }
            c.finish()
            _ = await run.value
            while await agent.busy { try await Task.sleep(nanoseconds: 50_000_000) }
            await recorder?.finish()
            exit(0)
        } catch { print("error", error); exit(1) }
    }
    app.run()
} else if args.count > 3, args[1] == "do" {
    // Chooses one menu command, or presses a button by its name. The tests use it to put an app back the way it was.
    _ = NSApplication.shared
    let hands = Computer()
    do {
        try hands.follow(args[2])
        if args[3].contains(" > ") { print(try hands.perform(Step(["do": "menu", "text": args[3]])!)); exit(0) }
        let m = try hands.look(.init(fresh: true)).text.firstMatch(of: try Regex("\\[(\\d+)\\] button \"\(NSRegularExpression.escapedPattern(for: args[3]))\""))
        guard let m, let id = m[1].substring.flatMap({ Int($0) }) else { print("There is no such button."); exit(1) }
        print(try hands.perform(Step(["do": "click", "id": id])!))
        exit(0)
    } catch { print(error.localizedDescription); exit(1) }
} else if args.count > 2, args[1] == "preview" {
    _ = NSApplication.shared
    MainActor.assumeIsolated { Preview.write(to: URL(fileURLWithPath: args[2])) }
} else if args.count > 2, args[1] == "preview-sessions" {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in await Preview.sessions(to: URL(fileURLWithPath: args[2]), dark: args.contains("dark"), args.count > 3 && args[3] != "dark" ? args[3] : ""); exit(0) }
    app.run()
} else if args.count > 1, args[1] == "look" {
    _ = NSApplication.shared
    let hands = Computer()
    try hands.follow(args.count > 2 ? args[2] : nil)
    let t = Date()
    let v = try hands.look(.init(picture: args.contains("picture"), fresh: true, whole: args.contains("whole")))
    if args.contains("menus") { print(hands.menus() ?? "no menus") }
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
