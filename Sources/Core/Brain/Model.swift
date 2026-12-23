import Foundation

public struct ModelConfig: Sendable {
    public var url = URL(string: "https://api.fireworks.ai/inference/v1/chat/completions")!
    public var model = "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
    public var key = ""
    /// Thinking briefly before acting costs about 0.3 s and avoids most rash choices.
    public var effort = "low"
    public init() {}

    /// The key lives in a file only this Mac account can read.
    public static var keyFile: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/screendive/fireworks.key") }
    public static func load() -> ModelConfig {
        var c = ModelConfig()
        c.key = (try? String(contentsOf: keyFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let m = ProcessInfo.processInfo.environment["SCREENDIVE_MODEL"] { c.model = m }
        if let e = ProcessInfo.processInfo.environment["SCREENDIVE_EFFORT"] { c.effort = e }
        return c
    }
    public static func save(key: String) throws {
        try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(key.utf8).write(to: keyFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
    }
}

struct ToolCall { var id = "", name = "", args = "" }

enum StreamEvent {
    case text(String)
    case thought(String)
    case call(index: Int, id: String?, name: String?, args: String)
    case usage(input: Int, cached: Int, output: Int)
}

struct ModelError: Error, LocalizedError {
    let status: Int, message: String
    var errorDescription: String? { message }
    var retryable: Bool { status == 0 || status == 408 || status == 429 || status >= 500 }
}

/// A reply on its way. Cancel it when it's no longer wanted.
final class Flight: @unchecked Sendable {
    let events: AsyncThrowingStream<StreamEvent, Error>
    private let task: Task<Void, Never>
    init(events: AsyncThrowingStream<StreamEvent, Error>, task: Task<Void, Never>) { self.events = events; self.task = task }
    func cancel() { task.cancel() }
}

/// One connection that stays open between requests.
final class ModelClient: @unchecked Sendable {
    private let session: URLSession
    init() {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: c)
    }

    /// Opens the connection early so the first request doesn't pay for the handshake.
    func warm(_ config: ModelConfig) {
        var r = URLRequest(url: URL(string: "https://api.fireworks.ai/inference/v1/models")!)
        r.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        r.httpMethod = "HEAD"
        session.dataTask(with: r).resume()
    }

    /// How much the model leans towards the first of two one-word answers, from 0 to 1. Nil if there's no answer in time.
    /// Most answers take 0.35 s, some 0.9. Asked twice at once, a slow one rarely matters, and the question is tiny.
    func weigh(_ config: ModelConfig, _ system: String, _ user: String, _ yes: String, _ no: String) async -> Double? {
        await withTaskGroup(of: Double?.self) { g in
            for _ in 0..<2 { g.addTask { await self.weighOnce(config, system, user, yes, no) } }
            for await a in g { if let a { g.cancelAll(); return a } }
            return nil
        }
    }

    private func weighOnce(_ config: ModelConfig, _ system: String, _ user: String, _ yes: String, _ no: String) async -> Double? {
        let body: [String: Any] = ["model": config.model, "max_tokens": 2, "temperature": 0, "reasoning_effort": "none", "logprobs": true, "top_logprobs": 5,
                                   "messages": [["role": "system", "content": system], ["role": "user", "content": user]]]
        var r = URLRequest(url: config.url, timeoutInterval: 3)
        r.httpMethod = "POST"
        r.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (d, _) = try? await session.data(for: r), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let c = (o["choices"] as? [[String: Any]])?.first, let l = c["logprobs"] as? [String: Any],
              let top = (l["content"] as? [[String: Any]])?.first?["top_logprobs"] as? [[String: Any]] else { return nil }
        var a = 0.0, b = 0.0
        for t in top {
            guard let word = (t["token"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !word.isEmpty, let p = t["logprob"] as? Double else { continue }
            if yes.hasPrefix(word) { a += exp(p) } else if no.hasPrefix(word) { b += exp(p) }
        }
        return a + b > 0 ? a / (a + b) : nil
    }

    func stream(_ config: ModelConfig, body: [String: Any], effort: String? = nil) -> Flight {
        var body = body
        body["model"] = config.model
        body["stream"] = true
        body["stream_options"] = ["include_usage": true]
        body["reasoning_effort"] = effort ?? config.effort
        body["temperature"] = 0
        var r = URLRequest(url: config.url)
        r.httpMethod = "POST"
        r.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("screendive-\(ProcessInfo.processInfo.processIdentifier)", forHTTPHeaderField: "x-session-affinity")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let request = r
        let (events, out) = AsyncThrowingStream<StreamEvent, Error>.makeStream()
        do {
            let task = Task { [session] in
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var text = ""
                        for try await l in bytes.lines { text += l; if text.count > 600 { break } }
                        let why = status == 401 || status == 403 ? "Fireworks rejected the API key." : "Fireworks error \(status). \(text.prefix(300))"
                        throw ModelError(status: status, message: why)
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if data == "[DONE]" { break }
                        guard let o = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { continue }
                        if let u = o["usage"] as? [String: Any] {
                            out.yield(.usage(input: u["prompt_tokens"] as? Int ?? 0,
                                             cached: (u["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0,
                                             output: u["completion_tokens"] as? Int ?? 0))
                        }
                        guard let delta = (o["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any] else { continue }
                        if let t = delta["reasoning_content"] as? String, !t.isEmpty { out.yield(.thought(t)) }
                        if let t = delta["content"] as? String, !t.isEmpty { out.yield(.text(t)) }
                        for c in delta["tool_calls"] as? [[String: Any]] ?? [] {
                            let f = c["function"] as? [String: Any]
                            out.yield(.call(index: c["index"] as? Int ?? 0, id: c["id"] as? String, name: f?["name"] as? String, args: f?["arguments"] as? String ?? ""))
                        }
                    }
                    out.finish()
                } catch let e as ModelError { out.finish(throwing: e) }
                catch is CancellationError { out.finish(throwing: CancellationError()) }
                catch { out.finish(throwing: ModelError(status: 0, message: "Connection problem: \(error.localizedDescription)")) }
            }
            return Flight(events: events, task: task)
        }
    }
}
