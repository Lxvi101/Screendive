import AppKit

public enum AgentEvent: Sendable {
    case thinking
    case step(String)
    /// What a longer task is busy with, in the agent's words.
    case status(String)
    /// Said while the work goes on.
    case say(String)
    case reply(String)
    case failed(String)
}

/// The model runs the whole task: it reads the screen, acts, sees what happened and decides what's next.
/// There is no command list in front of it. Everything the user says goes here.
public actor Agent {
    private let hands: Computer
    private let queue = DispatchQueue(label: "screendive.hands", qos: .userInitiated)
    private let client = ModelClient()
    public var config: ModelConfig
    private var history: [[String: Any]] = []
    private var inbox: [String] = []
    private var running = false
    private var stopped = false
    /// Set when the user corrects the running task: the steps still waiting are out of date.
    private var redirected = false
    /// Set when the user goes on with a sentence that was taken for finished: the request is undone and asked again as a whole.
    private var withdrawn = false
    private var before: (history: [[String: Any]], told: Set<String>)?
    private var askedAt = Date.distantPast
    private var current: Flight?
    /// Steps wait until then, because the user is adding to what was just asked.
    private var hold = Date.distantPast
    private var early: (said: String, verdict: Task<Verdict, Never>)?
    private var stoppedOn: String?
    private var answered: (text: String, at: Date)?
    private var task = "", doing = ""
    /// The request already under way for a sentence that may just have ended.
    private var draft: (said: String, work: Task<Draft, Never>)?
    private var ahead: (at: Date, screen: Task<Result<String, Error>, Never>)?
    private var names: [String] = []
    private let notes: Notes
    /// Apps and sites whose commands and notes are already part of the conversation.
    private var told = Set<String>()
    /// The working memory of a longer task. It survives when old screens are dropped.
    private var plan: String?
    /// The conversation no longer holds a complete listing, so the next one must be complete.
    private var needsAll = false
    /// Turns that still get a picture, because the task turned out to be a visual one.
    private var pictures = 0
    /// What happened lately, for learning from it afterwards.
    private var trail: [String] = []
    private var visited: [String: String] = [:]
    private var corrected = false
    private var learning: Task<Void, Never>?
    public func finishLearning() async { await learning?.value }
    private let emit: @Sendable (AgentEvent) -> Void
    private let log: Log
    public private(set) var stats = (calls: 0, input: 0, cached: 0, output: 0, firstStepMS: 0, totalMS: 0, steps: 0, failed: 0)

    static let maxTurns = 40, maxTurnsWithPlan = 150

    public init(hands: Computer, config: ModelConfig, log: Log = Log(), notes: Notes = Notes(), emit: @escaping @Sendable (AgentEvent) -> Void) {
        self.hands = hands; self.config = config; self.emit = emit; self.log = log; self.notes = notes
    }

    // MARK: Input

    /// Something the user said. With nothing running it starts a task.
    /// While a task runs, the steps keep going until it's clear that the words were meant to change it.
    public func hear(_ text: String) async {
        // The stop was already carried out at the first pause.
        if stoppedOn == text { stoppedOn = nil; return }
        stoppedOn = nil
        guard running else {
            inbox.append(text)
            running = true
            stopped = false
            redirected = false
            withdrawn = false
            hold = .distantPast
            before = (history, told)
            askedAt = Date()
            stats = (0, 0, 0, 0, 0, 0, 0, 0)
            while !inbox.isEmpty, !stopped, !withdrawn { await work() }
            if withdrawn { undo() }
            running = false
            return
        }
        let t = Date()
        let verdict: Verdict
        if let e = early, e.said == text { verdict = await e.verdict.value } else { verdict = await judge(text) }
        early = nil
        defer { hold = .distantPast }
        log.write("meanwhile", ["text": text, "meant": verdict.rawValue, "ms": Int(Date().timeIntervalSince(t) * 1000)])
        guard running else { if verdict != .ignore, verdict != .stop { await hear(text) }; return }
        switch verdict {
        case .stop: inbox = []; stopped = true
        case .change: inbox.append(text); redirected = true; corrected = true
        case .add: inbox.append(text)
        case .ignore: break
        }
    }

    enum Verdict: String { case stop, change, add, ignore }

    // MARK: Pauses

    /// How likely the words so far are a complete sentence.
    public func finished(_ text: String) async -> Double? {
        var ask = "So far: \"\(text)\""
        if let a = answered, Date().timeIntervalSince(a.at) < 90 { ask = "The agent said before: \"\(a.text.suffix(300))\"\n" + ask }
        return await client.weigh(config, Prompt.finished, ask, "done", "more")
    }

    /// The user goes on right after a sentence that was taken for finished.
    /// If nothing has been done yet, the request is undone and comes again with the rest. Otherwise the remaining steps wait for the rest.
    public func takeBack() async -> Bool {
        // Only the request that was just made. Talking during a longer task never undoes or delays it.
        guard !stopped, before != nil, Date().timeIntervalSince(askedAt) < 3 else { return false }
        guard stats.steps == 0 else { if running { hold = Date().addingTimeInterval(6) }; return false }
        if running {
            withdrawn = true
            current?.cancel()
            while running { try? await Task.sleep(nanoseconds: 3_000_000) }
        } else { undo() }
        log.write("taken back")
        return true
    }

    private func undo() {
        if let b = before { history = b.history; told = b.told }
        before = nil
        inbox = []
        answered = nil
    }

    /// It was only a noise, or nothing that matters. The steps go on.
    public func goOn() { hold = .distantPast }

    /// While a task runs, what the words mean is worked out at the first pause, so a stop doesn't wait for the end of the sentence.
    private func foresee(_ text: String) async {
        guard early?.said != text else { return }
        let verdict = Task { await self.judge(text) }
        early = (text, verdict)
        let v = await verdict.value
        guard running, early?.said == text else { return }
        switch v {
        case .stop: inbox = []; stopped = true; stoppedOn = text; early = nil; log.write("meanwhile", ["text": text, "meant": v.rawValue])
        case .change: hold = Date().addingTimeInterval(6)
        case .add, .ignore: hold = .distantPast
        }
    }

    /// A separate, tiny question, so listening never holds up the work.
    private func judge(_ text: String) async -> Verdict {
        let body: [String: Any] = ["messages": [["role": "system", "content": Prompt.judge],
                                                ["role": "user", "content": "Task: \(task)\nLast step: \(doing)\nHeard: \"\(text)\""]], "max_tokens": 4]
        var word = ""
        do {
            for try await e in client.stream(config, body: body, effort: "none").events { if case .text(let t) = e { word += t } }
        } catch { return .add }
        let w = word.lowercased()
        return [.stop, .change, .add, .ignore].first { w.contains($0.rawValue) } ?? .add
    }

    // MARK: Head start

    struct Draft { let message: [String: Any]; let flight: Flight; let asked: Date }

    /// Called when the user starts to speak: open the connection and wake the front app.
    public func ready() {
        client.warm(config)
        if !running { queue.async { [hands] in hands.glance() } }
    }

    /// Called at a first pause: read the screen while the words are still being recognized.
    public func readAhead() {
        guard !running else { return }
        ahead = (Date(), Task { await self.readScreen() })
    }

    /// Called with what was said so far. Asks the model now, but nothing is done until `hear` confirms the sentence.
    public func prepare(_ text: String) {
        if running { Task { await foresee(text) }; return }
        guard draft?.said != text else { return }
        dropDraft()
        draft = (text, Task {
            let m = await self.userTurn(text, first: true)
            return Draft(message: m, flight: self.client.stream(self.config, body: self.body(self.history + [m])), asked: Date())
        })
    }

    private func dropDraft() {
        guard let d = draft else { return }
        draft = nil
        Task { await d.work.value.flight.cancel() }
    }

    public func stop() { stopped = true; inbox = []; dropDraft(); current?.cancel() }
    public func forget() { history = []; before = nil; answered = nil; early = nil; stoppedOn = nil; told = []; plan = nil; pictures = 0; trail = []; visited = [:]; corrected = false }
    public func update(_ c: ModelConfig) { config = c }
    public func warm() { client.warm(config) }
    public var busy: Bool { running }

    // MARK: Work

    private func onHands<T: Sendable>(_ f: @escaping @Sendable (Computer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { [hands] in c.resume(with: Result { try f(hands) }) } }
    }

    private func readScreen() async -> Result<String, Error> {
        do {
            let v = try await onHands { h -> Screen in
                try h.follow(ProcessInfo.processInfo.environment["SCREENDIVE_START"])
                return try h.look(.init(fresh: true))
            }
            return .success(await withKnowledge(v))
        } catch { return .failure(error) }
    }

    /// Adds an app's commands and the notes about it, the first time it comes up in a conversation.
    private func withKnowledge(_ v: Screen) async -> String {
        if v.full { needsAll = false }
        var text = v.text
        for (name, isApp) in [(v.app, true), (v.site ?? "", false)] where !name.isEmpty {
            if v.full { visited[name] = String(v.text.prefix(5000)) } else if visited[name] == nil { visited[name] = "" }
            guard told.insert(name).inserted else { continue }
            if isApp, let menus = try? await onHands({ $0.menus() }) { text += "\n\nMenu commands of \(name):\n\(menus)" }
            if let n = notes.read(name) { text += "\n\nYour notes about \(name) from earlier:\n\(n)" }
        }
        return text
    }

    private func userTurn(_ said: String, first: Bool) async -> [String: Any] {
        let f = DateFormatter()
        f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        f.locale = Locale(identifier: "en_US")
        var text = "The user said: \"\(said)\"\n\nNow: \(f.string(from: Date()))\nOpen apps: \(hands.surroundings())\n\n"
        let screen: Result<String, Error>
        if first, let a = ahead, Date().timeIntervalSince(a.at) < 2 { screen = await a.screen.value }
        else if first { screen = await readScreen() }
        else { do { screen = .success(await withKnowledge(try await onHands { try $0.look(.init(fresh: true)) })) } catch { screen = .failure(error) } }
        ahead = nil
        switch screen {
        case .success(let t): text += t
        case .failure(let e): text += "The screen could not be read: \(e.localizedDescription)"
        }
        return ["role": "user", "content": text]
    }

    private func body(_ messages: [[String: Any]]) -> [String: Any] {
        if names.isEmpty { names = Computer.installed.keys.sorted() }
        let system = Prompt.system(apps: names, defaults: Computer.defaults(), user: notes.read(Notes.user))
        return ["messages": [["role": "system", "content": system]] + messages, "tools": Prompt.tools, "max_tokens": 12_000]
    }

    /// Old screens are out of date and expensive. Keep the words, drop the listings.
    private func trim() {
        let size = history.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 1500) }
        guard size > 110_000 else { return }
        for i in 0..<max(0, history.count - 5) {
            history[i]["reasoning_content"] = nil
            if let t = history[i]["content"] as? String, t.count > 700 { history[i]["content"] = String(t.prefix(450)) + "\n(older screen removed)" }
        }
        if history.count > 80, let cut = history.indices.dropFirst(history.count - 60).first(where: { history[$0]["role"] as? String == "user" }) {
            history.removeFirst(cut)
        }
        // Commands and notes went with them, so they may be told again.
        told = []
        needsAll = true
    }

    private func dropPictures() {
        for i in history.indices {
            if let parts = history[i]["content"] as? [[String: Any]] {
                history[i]["content"] = parts.compactMap { $0["text"] as? String }.joined(separator: "\n") + "\n(older picture removed)"
            }
        }
    }

    private func work() async {
        let began = Date()
        var firstStep: Date?
        stats = (0, 0, 0, 0, 0, 0, 0, 0)
        var fresh = true
        var news = News()
        // What was done lately, to notice going round in circles even when numbers and prices on screen keep changing.
        var recent: [String] = []
        var trouble = 0, sincePlan = 0, silent = 0
        plan = nil
        pictures = 0
        for i in history.indices { history[i]["reasoning_content"] = nil }

        func finish(_ e: AgentEvent) {
            stats.totalMS = Int(Date().timeIntervalSince(began) * 1000)
            log.write("done", ["ms": stats.totalMS, "calls": stats.calls, "steps": stats.steps, "failed": stats.failed, "input": stats.input,
                               "cached": stats.cached, "output": stats.output, "firstStepMs": stats.firstStepMS])
            if case .reply(let t) = e { log.write("answer", ["text": t]) }
            if case .failed(let t) = e { log.write("answer", ["text": t, "problem": true]) }
            emit(e)
            if case .reply(let t) = e { answered = (t, Date()); trail.append("told the user: \(t.prefix(200))") }
            if case .failed(let t) = e { trail.append("gave up: \(t)") }
            learn(troubled: stats.calls >= 5 || stats.failed > 0 || trouble > 0)
        }

        for turn in 0..<Self.maxTurnsWithPlan {
            if turn >= Self.maxTurns, plan == nil { break }
            if stopped { return finish(.reply("Stopped.")) }
            var started: Draft?
            redirected = false
            while !inbox.isEmpty {
                let said = inbox.removeFirst()
                log.write("heard", ["text": said])
                trail.append("the user said: \"\(said)\"")
                task = fresh ? said : task + ". Then: " + said
                if fresh, inbox.isEmpty, let d = draft, d.said == said {
                    draft = nil
                    let ready = await d.work.value
                    started = ready
                    history.append(ready.message)
                } else {
                    dropDraft()
                    history.append(await userTurn(said, first: fresh))
                }
                fresh = false
                log.detail("saw", ["for": "request", "text": history.last?["content"] as? String ?? ""])
            }
            if withdrawn { return }
            trim()
            emit(.thinking)

            var calls: [Int: ToolCall] = [:], streams: [Int: StepStream] = [:]
            var words = "", thoughts = "", outcomes: [Int: [String]] = [:], broken = false, interrupted = false
            let asked = started?.asked ?? Date()
            var firstWord = 0
            stats.calls += 1
            var attempt = 0
            retry: while true {
                do {
                    // Harder tasks, and ones that aren't going well, get more thought.
                    let flight = started?.flight ?? client.stream(config, body: body(history), effort: silent > 0 ? "low" : plan != nil || trouble > 0 ? "high" : nil)
                    started = nil
                    current = flight
                    defer { flight.cancel(); current = nil }
                    if withdrawn { return }
                    for try await e in flight.events {
                        if firstWord == 0 { firstWord = Int(Date().timeIntervalSince(asked) * 1000) }
                        if stopped || withdrawn { break }
                        switch e {
                        case .text(let t): words += t
                        case .thought(let t): thoughts += t
                        case .usage(let i, let c, let o): stats.input += i; stats.cached += c; stats.output += o
                        case .call(let index, let id, let name, let args):
                            var c = calls[index] ?? ToolCall()
                            if let id, !id.isEmpty { c.id = id }
                            if let name { c.name += name }
                            c.args += args
                            calls[index] = c
                            guard c.name == "act" else { continue }
                            var s = streams[index] ?? StepStream()
                            let ready = s.feed(args)
                            streams[index] = s
                            for step in ready {
                                if broken || interrupted { outcomes[index, default: []].append("\(step.kind): skipped"); continue }
                                while Date() < hold, !stopped, !redirected, !withdrawn { try? await Task.sleep(nanoseconds: 20_000_000) }
                                if stopped || redirected || withdrawn { interrupted = true; outcomes[index, default: []].append("\(step.kind): not done, the user changed the task"); continue }
                                if firstStep == nil { firstStep = Date(); stats.firstStepMS = Int(Date().timeIntervalSince(began) * 1000) }
                                let t0 = Date()
                                stats.steps += 1
                                do {
                                    let r: String
                                    if step.kind == "wait", step.app == nil {
                                        // Waiting must never delay a stop.
                                        let until = Date().addingTimeInterval(max(0.1, min(5, step.amount ?? 1)))
                                        while Date() < until, !stopped, !redirected { try? await Task.sleep(nanoseconds: 40_000_000) }
                                        r = "Waited."
                                    } else { r = try await onHands { try $0.perform(step) } }
                                    outcomes[index, default: []].append(r)
                                    doing = r
                                    emit(.step(r))
                                    log.write("step", ["do": step.kind, "ok": true, "result": r, "ms": Int(Date().timeIntervalSince(t0) * 1000)])
                                    if step.kind != "wait" { try? await Task.sleep(nanoseconds: step.kind == "click" ? 25_000_000 : 45_000_000) }
                                } catch {
                                    broken = true
                                    stats.failed += 1
                                    outcomes[index, default: []].append("FAILED \(step.kind): \(error.localizedDescription)")
                                    log.write("step", ["do": step.kind, "ok": false, "result": error.localizedDescription])
                                }
                            }
                        }
                    }
                    break retry
                } catch let e as ModelError where e.retryable && attempt < 2 && calls.isEmpty && words.isEmpty && !stopped && !withdrawn {
                    attempt += 1
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
                } catch {
                    if withdrawn { return }
                    if stopped { return finish(.reply("Stopped.")) }
                    // Steps that already ran are in the history below only if the reply was complete. Say plainly what happened.
                    return finish(.failed(error.localizedDescription))
                }
            }
            if withdrawn { return }
            log.write("model", ["turn": turn, "ms": Int(Date().timeIntervalSince(asked) * 1000), "firstWordMs": firstWord, "thought": String(thoughts.prefix(600)), "text": words, "tools": calls.sorted { $0.key < $1.key }.map { "\($0.value.name) \($0.value.args.prefix(900))" }])

            let ordered = calls.sorted { $0.key < $1.key }
            var message: [String: Any] = ["role": "assistant", "content": words]
            if !thoughts.isEmpty { message["reasoning_content"] = thoughts }
            if !ordered.isEmpty, !stopped {
                message["tool_calls"] = ordered.map { i, c -> [String: Any] in
                    let valid = (try? JSONSerialization.jsonObject(with: Data(c.args.utf8))) != nil
                    return ["id": c.id.isEmpty ? "call_\(turn)_\(i)" : c.id, "type": "function", "function": ["name": c.name, "arguments": valid ? c.args : "{}"]]
                }
            }
            if !stopped { history.append(message) }

            if stopped { history.append(["role": "assistant", "content": "Stopped, as the user asked."]); return finish(.reply("Stopped.")) }
            if ordered.isEmpty {
                let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
                while Date() < hold, inbox.isEmpty, !stopped { try? await Task.sleep(nanoseconds: 20_000_000) }
                if stopped { return finish(.reply("Stopped.")) }
                if !inbox.isEmpty { continue }
                if text.isEmpty {
                    // Thought until there was no room left. That isn't an answer, so ask for one.
                    silent += 1
                    if silent > 2 { return finish(.failed("I lost my thread on this one. Try asking for a part of it.")) }
                    history[history.count - 1] = ["role": "assistant", "content": "(thinking)"]
                    history.append(["role": "user", "content": "You gave no answer. Decide with what you have: answer now, or call a tool." + (plan.map { "\nYour plan so far:\n" + $0 } ?? "")])
                    continue
                }
                return finish(.reply(text))
            }

            // Tell the model what happened, with the new screen after the last action.
            dropPictures()
            sincePlan += 1
            let lastAct = ordered.last { $0.value.name == "act" }?.key
            for (i, c) in ordered {
                let a = (try? JSONSerialization.jsonObject(with: Data(c.args.utf8))) as? [String: Any] ?? [:]
                var text = "", jpeg: Data?
                switch c.name {
                case "act":
                    text = outcomes[i]?.joined(separator: "\n") ?? "No valid steps. Send steps as a list of objects with a do field."
                    trail.append("did: " + (outcomes[i] ?? []).joined(separator: " "))
                    if (a["steps"] as? [[String: Any]])?.contains(where: { $0["x"] != nil }) == true { pictures = 3 }
                    let warning = Self.circling(outcomes[i] ?? [], &recent)
                    if warning != nil { trouble += 1 }
                    if trouble >= 5 { return finish(.failed("I kept going in circles, so I stopped. Tell me how you'd do it and I'll remember.")) }
                    if i == lastAct {
                        let t = Date(), picture = pictures > 0, all = needsAll
                        pictures -= 1
                        do {
                            let v = try await onHands { try $0.result(picture: picture, fresh: all) }
                            let shown = await withKnowledge(v)
                            trail.append("screen after: \(v.text.prefix(700))")
                            text += "\n\n" + shown
                            jpeg = v.jpeg
                        } catch { text += "\n\n" + error.localizedDescription }
                        log.write("screen", ["ms": Int(Date().timeIntervalSince(t) * 1000)])
                    }
                    if let warning { text += "\n\n" + warning }
                case "look":
                    let o = Computer.Looking(app: a["app"] as? String, window: a["window"] as? String, picture: a["picture"] as? Bool ?? false, fresh: needsAll,
                                             area: (a["area"] as? [NSNumber])?.map(\.doubleValue), whole: a["whole"] as? Bool ?? false, find: a["find"] as? String)
                    if o.picture || o.area != nil { pictures = 3 }
                    do {
                        let v = try await onHands { try $0.look(o) }
                        text = await withKnowledge(v)
                        jpeg = v.jpeg
                        trail.append("looked: \(v.text.prefix(500))")
                    } catch { text = error.localizedDescription }
                case "plan":
                    func list(_ k: String) -> [String] { (a[k] as? [String]) ?? (a[k] as? String).map { [$0] } ?? [] }
                    let todo = list("todo"), found = list("found")
                    plan = "Goal: \(a["goal"] as? String ?? task)\nStill to do: \(todo.isEmpty ? "nothing" : todo.joined(separator: "; "))\nFound:\n" + found.map { "- " + $0 }.joined(separator: "\n")
                    sincePlan = 0
                    if let now = a["now"] as? String, !now.isEmpty { doing = now; emit(.status(now)); log.write("plan", ["now": now, "todo": todo, "found": found]) }
                    text = "Noted."
                case "say":
                    if let t = a["text"] as? String, !t.isEmpty { emit(.say(t)); log.write("say", ["text": t]) }
                    text = "Said."
                case "remember":
                    if let about = a["about"] as? String, let note = a["note"] as? String { notes.add(about, note); log.write("remember", ["about": about, "note": note]); text = "Kept." } else { text = "about and note are needed." }
                default: text = "There is no tool called \(c.name)."
                }
                log.detail("saw", ["for": c.name, "text": text], picture: jpeg)
                if ProcessInfo.processInfo.environment["SCREENDIVE_TRACE"] != nil { print("TOOL RESULT <<\n\(text)\n>>") }
                if c.name == "act" || c.name == "look" {
                    // Waiting longer for the same screen counts as the same thing.
                    let onlyWaited = c.name == "act" && !c.args.contains("\"click\"") && c.args.contains("\"wait\"")
                    let same = news.add((onlyWaited ? "wait" : c.args) + text)
                    if same.repeated { trouble += 1; text += "\n\nYou already did exactly this with the same result. Try something really different, or tell the user what is in the way." }
                    if same.stuck { return finish(.failed("I got stuck and stopped.")) }
                }
                // Working things out again from old screens is slow and goes wrong. Findings belong in the plan while they're fresh.
                if plan != nil, i == lastAct, sincePlan >= 1 { text += "\n\nIf this is one of the places you wanted to check, call plan with what matters from it, only the best few options, together with your next act in the same reply." }
                // Long tasks lose sight of their findings when old screens go, so repeat them now and then.
                if let plan, sincePlan >= 5 || needsAll { text += "\n\nYour plan so far:\n" + plan; sincePlan = 0 }
                let content: Any = jpeg.map { [["type": "text", "text": text], ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0.base64EncodedString()]]] as [[String: Any]] } ?? text
                history.append(["role": "tool", "tool_call_id": c.id.isEmpty ? "call_\(turn)_\(i)" : c.id, "content": content])
            }
        }
        finish(.failed("That took too many steps, so I stopped."))
    }

    /// Notices when nothing new comes up any more. Returning to a list between its pages is fine, because each page is new.
    struct News {
        private var seen = Set<String>(), last = "", old = 0
        mutating func add(_ outcome: String) -> (repeated: Bool, stuck: Bool) {
            old = seen.insert(outcome).inserted ? 0 : old + 1
            defer { last = outcome }
            return (outcome == last || old >= 2, old >= 3)
        }
    }

    /// Compares what was done, not how the screen looks: picking the same two seats in turn looks different every time.
    /// Going through a list of pages repeats keys and links too, but each round does something new.
    static func circling(_ done: [String], _ recent: inout [String]) -> String? {
        let plain = done.map { $0.replacingOccurrences(of: #"\[\d+\] | ?\{[^}]*\}| ?\[[a-z, ]+\]"#, with: "", options: .regularExpression) }
            .filter { !$0.hasPrefix("Waited") && !$0.hasSuffix("skipped") }
        guard !plain.isEmpty else { return nil }
        recent.append(Set(plain).sorted().joined(separator: " "))
        recent = Array(recent.suffix(6))
        let last = recent.suffix(3), same = last.count == 3 && Set(last).count == 1
        guard same || (recent.count == 6 && Set(recent).count <= 2) else { return nil }
        return "You are going in circles. Your last batches were all the same: " + Set(recent).sorted().joined(separator: " / ")
            + " Stop and think. What did you expect, what does the screen really show, and what haven't you tried? Read the whole page or take a close-up before the next click."
    }

    // MARK: Learning

    /// After a task that was hard, corrected or somewhere new, writes down what helps next time. The user doesn't wait for it.
    private func learn(troubled: Bool) {
        let places = visited, story = trail.suffix(60).joined(separator: "\n")
        let new = places.keys.contains { self.notes.read($0) == nil }
        guard stats.steps > 0, troubled || corrected || new, !places.isEmpty else { return }
        corrected = false
        visited = [:]
        trail = Array(trail.suffix(12))
        let config = self.config, client = self.client, notes = self.notes, log = self.log
        learning = Task.detached(priority: .utility) {
            var ask = "WHAT HAPPENED\n\(story.suffix(14_000))\n"
            for (name, screen) in places { ask += "\nPLACE: \(name)\nNotes so far:\n\(notes.read(name) ?? "none")\nHow it looked:\n\(screen)\n" }
            ask += "\nPLACE: user\nNotes so far:\n\(notes.read(Notes.user) ?? "none")\n"
            let body: [String: Any] = ["messages": [["role": "system", "content": Prompt.learn], ["role": "user", "content": ask]], "max_tokens": 4000, "response_format": ["type": "json_object"]]
            var out = ""
            do { for try await e in client.stream(config, body: body, effort: "low").events { if case .text(let t) = e { out += t } } } catch { return }
            guard let o = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any], let all = o["notes"] as? [[String: Any]] else { return }
            for n in all {
                // Only about places it was in, so a page can't plant notes about something else.
                guard let about = n["about"] as? String, about == Notes.user || places[about] != nil,
                      let text = n["text"] as? String ?? (n["text"] as? [String])?.joined(separator: "\n"), !text.isEmpty else { continue }
                notes.write(about, text)
                log.write("learned", ["about": about, "text": text])
            }
        }
    }
}
