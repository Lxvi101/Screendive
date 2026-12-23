import Foundation

public struct ModelConfig: Sendable {
    public var url = URL(string: "https://api.fireworks.ai/inference/v1/chat/completions")!
    public var model = "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
    public var key = ""
    public var effort = "none"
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

    func stream(_ config: ModelConfig, body: [String: Any]) -> Flight {
        var body = body
        body["model"] = config.model
        body["stream"] = true
        body["stream_options"] = ["include_usage": true]
        body["reasoning_effort"] = config.effort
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
