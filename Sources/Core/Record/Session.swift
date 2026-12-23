import Foundation

/// A recorded session, read back from its folder.
public struct Session {
    /// Something that probably went wrong, found by the app or marked by the user.
    public struct Moment { public let t: Double, kind: String, detail: String, marked: Bool }

    public let folder: URL
    public let events: [[String: Any]]
    public var name: String { folder.lastPathComponent }
    public var voice: URL { folder.appendingPathComponent("voice.wav") }
    public var film: URL? { let f = folder.appendingPathComponent("screen.mp4"); return FileManager.default.fileExists(atPath: f.path) ? f : nil }
    private var marksFile: URL { folder.appendingPathComponent("marks.json") }

    /// Newest first.
    public static func all(in root: URL = Recorder.folder) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("log.jsonl").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public init(_ folder: URL) {
        self.folder = folder
        events = ((try? String(contentsOf: folder.appendingPathComponent("log.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    private static func time(_ e: [String: Any]) -> Double { e["t"] as? Double ?? 0 }

    // MARK: Marks

    public static let kinds = ["too soon", "misheard", "wrong"]
    public var marks: [[String: Any]] {
        ((try? Data(contentsOf: marksFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [[String: Any]] ?? []
    }
    /// Adds a mark, or removes the one that is already there.
    public func mark(_ kind: String, at t: Double) {
        guard Self.kinds.contains(kind) else { return }
        var all = marks
        if let i = all.firstIndex(where: { $0["kind"] as? String == kind && abs(Self.time($0) - t) < 0.5 }) { all.remove(at: i) }
        else { all.append(["t": (t * 100).rounded() / 100, "kind": kind]) }
        guard let d = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) else { return }
        try? d.write(to: marksFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marksFile.path)
    }

    public var moments: [Moment] {
        var out: [Moment] = []
        for (i, e) in events.enumerated() {
            let t = Self.time(e), text = e["text"] as? String ?? ""
            switch e["event"] as? String {
            case "resumed": out.append(.init(t: t, kind: "too soon", detail: "went on \(e["after"] as? Double ?? 0) s after “\(text)”", marked: false))
            case "turn" where (e["waited"] as? Double ?? 0) >= 2.4:
                // Waited for more, and nothing came.
                if !events[(i + 1)...].contains(where: { $0["event"] as? String == "speaking" && Self.time($0) - t < 4 }) {
                    out.append(.init(t: t, kind: "slow", detail: "waited \(e["waited"] as? Double ?? 0) s after “\(text)”", marked: false))
                }
            case "meanwhile" where ["change", "stop"].contains(e["meant"] as? String ?? ""): out.append(.init(t: t, kind: e["meant"] as? String == "stop" ? "stopped" : "corrected", detail: "“\(text)”", marked: false))
            case "answer" where e["problem"] as? Bool == true: out.append(.init(t: t, kind: "gave up", detail: text, marked: false))
            case "step" where e["ok"] as? Bool == false: out.append(.init(t: t, kind: "failed step", detail: e["result"] as? String ?? "", marked: false))
            default: break
            }
        }
        out += marks.map { .init(t: Self.time($0), kind: $0["kind"] as? String ?? "", detail: "marked by the user", marked: true) }
        return out.sorted { $0.t < $1.t }
    }

    // MARK: Reading

    /// The session as text, for finding out what went wrong.
    public var story: String {
        func clock(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }
        var lines = ["\(name) · \(clock(events.last.map(Self.time) ?? 0)) long · \(folder.path)"], started = 0.0
        for e in events {
            let t = Self.time(e), text = e["text"] as? String ?? ""
            switch e["event"] as? String {
            case "speaking": started = t
            case "turn":
                let p = Turn.finished(tone: e["tone"] as? Double, sense: e["sense"] as? Double).map { String(format: ", finished %.0f %%", $0 * 100) } ?? ""
                lines.append("\(clock(started))–\(clock(t))  YOU    \(text)   (waited \(e["waited"] as? Double ?? 0) s\(p))")
            case "resumed": lines.append("\(clock(t))  ↩︎      went on after \(e["after"] as? Double ?? 0) s, \(e["takenBack"] as? Bool == true ? "request taken back" : "steps were already done")")
            case "meanwhile": lines.append("\(clock(t))  …      “\(text)” meant: \(e["meant"] as? String ?? "?")")
            case "step": lines.append("\(clock(t))  \(e["ok"] as? Bool == false ? "FAILED" : "did   ") \(e["result"] as? String ?? "")")
            case "model": if let th = e["thought"] as? String, !th.isEmpty { lines.append("\(clock(t))  thought \(th.replacingOccurrences(of: "\n", with: " ").prefix(300))") }
            case "plan": lines.append("\(clock(t))  plan   \(e["now"] as? String ?? "")")
            case "say", "answer": lines.append("\(clock(t))  SAID   \(text)")
            case "error", "no film", "film ended": lines.append("\(clock(t))  \(e["event"] as? String ?? "")  \(text)\(e["why"] as? String ?? "")")
            default: break
            }
        }
        let m = moments
        if !m.isEmpty { lines.append("Look at:"); lines += m.map { "  \(clock($0.t))  \($0.kind)\($0.marked ? " (marked)" : "")  \($0.detail)" } }
        return lines.joined(separator: "\n")
    }

    /// Everything the viewer draws.
    public func view() -> [String: Any] {
        let hidden: Set<String> = ["saw", "screen", "model", "transcribed", "heard", "done", "learned"]
        var o: [String: Any] = ["id": name, "events": events.filter { !hidden.contains($0["event"] as? String ?? "") }, "length": events.last.map(Self.time) ?? 0,
                                "moments": moments.map { ["t": $0.t, "kind": $0.kind, "detail": $0.detail, "marked": $0.marked] as [String: Any] }]
        if film != nil, let f = events.first(where: { $0["event"] as? String == "film" }) { o["film"] = f["start"] as? Double ?? 0 }
        o["wave"] = wave()
        return o
    }

    /// Loudness, 20 times a second, from 0 to 100.
    private func wave() -> [Int] {
        guard let d = try? Data(contentsOf: voice), d.count > 44 else { return [] }
        return d.dropFirst(44).withUnsafeBytes { raw -> [Int] in
            let n = raw.count / 2, step = 800
            return stride(from: 0, to: n, by: step).map { i in
                var top = 0
                for j in stride(from: i, to: min(i + step, n), by: 4) { top = max(top, abs(Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: j * 2, as: Int16.self))))) }
                return min(100, Int((Double(top) / 32_767).squareRoot() * 125))
            }
        }
    }

    /// Date, first words and whether something went wrong, for the list.
    public var summary: [String: Any] {
        ["id": name, "title": events.first { $0["event"] as? String == "turn" }?["text"] as? String ?? "", "bad": moments.contains { ["too soon", "gave up", "stopped", "corrected"].contains($0.kind) || $0.marked }]
    }
}
