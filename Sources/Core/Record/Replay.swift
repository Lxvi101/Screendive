import Foundation

/// Runs recorded voices through today's listening code and compares when each sentence counted as over, then and now.
/// Nothing is clicked and no request is carried out.
public enum Replay {
    public struct Turn: Sendable { public var text: String, at: Double, waited: Double, wentOn: Double? }

    /// Hears a recording as if it came from the microphone.
    public static func hear(_ samples: [Float], _ recognizer: Recognizer, _ turn: TurnModel?, language: String? = nil, sense: @escaping @Sendable (String) async -> Double?) async throws -> [Turn] {
        final class Out: @unchecked Sendable { var turns: [Turn] = []; let lock = NSLock() }
        let out = Out(), clock = Clock()
        let l = try await Listener(recognizer: recognizer) { _ in }
        l.turn = turn
        l.language = language
        l.finished = sense
        l.replaying = true
        l.takeBack = { false }
        l.note = { event, f in
            out.lock.withLock {
                if event == "turn", let t = f["text"] as? String, Listener.meansSomething(t) { out.turns.append(.init(text: t, at: clock.now, waited: f["waited"] as? Double ?? 0, wentOn: nil)) }
                if event == "resumed", !out.turns.isEmpty { out.turns[out.turns.count - 1].wentOn = f["after"] as? Double }
            }
        }
        let (stream, c) = AsyncStream<[Float]>.makeStream()
        // Quiet at the end, so the last sentence can count as over.
        let all = samples + (0..<72_000).map { _ in Float.random(in: -0.0003...0.0003) }
        for i in stride(from: 0, to: all.count, by: 320) { c.yield(Array(all[i..<min(i + 320, all.count)])) }
        c.finish()
        await l.run(clock.count(stream))
        return out.turns
    }

    /// Knows how much of the recording has been heard.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var now: Double { lock.withLock { Double(n) / 16_000 } }
        func count(_ s: AsyncStream<[Float]>) -> AsyncStream<[Float]> {
            var i = s.makeAsyncIterator()
            return AsyncStream { let x = await i.next(); if let x { self.lock.withLock { self.n += x.count } }; return x }
        }
    }

    /// What happened when the session was recorded.
    public static func recorded(_ s: Session) -> [Turn] {
        var out: [Turn] = []
        for e in s.events {
            let t = e["t"] as? Double ?? 0
            if e["event"] as? String == "turn", let text = e["text"] as? String, Listener.meansSomething(text) { out.append(.init(text: text, at: t, waited: e["waited"] as? Double ?? 0, wentOn: nil)) }
            if e["event"] as? String == "resumed", !out.isEmpty { out[out.count - 1].wentOn = e["after"] as? Double }
        }
        return out
    }
}
