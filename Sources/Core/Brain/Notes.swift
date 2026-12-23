import Foundation

/// What Screendive has learned, as plain text files the user can read, change and delete.
/// One file per app, one per website, one about the user.
public final class Notes: @unchecked Sendable {
    public static let folder: URL = ProcessInfo.processInfo.environment["SCREENDIVE_NOTES"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Screendive/Notes")
    public static let user = "user"
    static let maxLines = 14, maxLine = 170

    private let folder: URL
    private let lock = NSLock()
    public init(folder: URL = Notes.folder) { self.folder = folder }

    private func file(_ about: String) -> URL? {
        let name = about.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "-" }.reduce(into: "") { $0.append($1) }
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return name.isEmpty ? nil : folder.appendingPathComponent(String(name.prefix(80)) + ".md")
    }

    /// One bullet per line, without duplicates, short enough to send along every time.
    static func tidy(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-•* \t")) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && seen.insert($0.lowercased()).inserted }.map { String($0.prefix(maxLine)) }
    }

    public func read(_ about: String) -> String? {
        guard let f = file(about), let t = lock.withLock({ try? String(contentsOf: f, encoding: .utf8) }) else { return nil }
        let lines = Self.tidy(t)
        return lines.isEmpty ? nil : lines.suffix(Self.maxLines).map { "- " + $0 }.joined(separator: "\n")
    }

    /// Replaces the notes about something. An empty text removes them.
    public func write(_ about: String, _ text: String) {
        guard let f = file(about) else { return }
        let lines = Self.tidy(text).suffix(Self.maxLines)
        lock.withLock {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if lines.isEmpty { try? FileManager.default.removeItem(at: f); return }
            try? Data(("# \(about)\n\n" + lines.map { "- " + $0 }.joined(separator: "\n") + "\n").utf8).write(to: f, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
        }
    }

    public func add(_ about: String, _ note: String) { write(about, (read(about) ?? "") + "\n" + note) }
}
