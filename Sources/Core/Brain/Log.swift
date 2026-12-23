import Foundation

/// A readable record of each session on this Mac only: what was heard, each step and its result.
public final class Log: @unchecked Sendable {
    public static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Screendive/session.jsonl")
    private let queue = DispatchQueue(label: "screendive.log")
    private let echo: Bool
    /// The session being recorded gets everything the log gets, and more.
    public var recorder: Recorder? { get { lock.withLock { recording } } set { lock.withLock { recording = newValue } } }
    private var recording: Recorder?
    private let lock = NSLock()
    public init(echo: Bool = false) {
        self.echo = echo
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    /// Long things, such as everything the agent read. Only kept with a recorded session.
    public func detail(_ event: String, _ fields: [String: Any], picture: Data? = nil) { recorder?.write(event, fields, picture: picture) }

    public func write(_ event: String, _ fields: [String: Any] = [:]) {
        recorder?.write(event, fields)
        var o = fields
        o["event"] = event
        o["at"] = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        guard var d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        d.append(10)
        queue.async { [echo] in
            if echo { FileHandle.standardError.write(d) }
            let path = Self.file.path
            if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size > 5_000_000 {
                try? FileManager.default.removeItem(atPath: path + ".old")
                try? FileManager.default.moveItem(atPath: path, toPath: path + ".old")
            }
            if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        }
    }
    public func flush() { queue.sync {} }
}
