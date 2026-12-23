import Foundation

/// Keeps one session in a folder: the voice, a film of the screen, and everything that was heard, decided, read and done, on one clock.
/// Nothing in it leaves this Mac.
public final class Recorder: @unchecked Sendable {
    public static let folder = ProcessInfo.processInfo.environment["SCREENDIVE_SESSIONS"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Screendive/Sessions")
    /// All sessions together. The oldest films go first, because they need by far the most room.
    static let budget = 2_000_000_000, freeNeeded = 1_500_000_000

    public let folder: URL
    private let began = Date()
    private let queue = DispatchQueue(label: "screendive.recorder", qos: .utility)
    private let log: FileHandle, voice: FileHandle
    private var samples = 0, pictures = 0, sized = 0, open = true, full = false
    private var film: Film? { get { lock.withLock { filming } } set { lock.withLock { filming = newValue } } }
    private var filming: Film?
    private let lock = NSLock()

    public init() throws {
        let fm = FileManager.default, f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var root = Self.folder
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? root.setResourceValues(v)
        let place = root.appendingPathComponent(f.string(from: began))
        folder = place
        try fm.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        func make(_ name: String, _ d: Data) throws -> FileHandle {
            let u = place.appendingPathComponent(name)
            fm.createFile(atPath: u.path, contents: d, attributes: [.posixPermissions: 0o600])
            let h = try FileHandle(forWritingTo: u)
            try h.seekToEnd()
            return h
        }
        log = try make("log.jsonl", Data())
        voice = try make("voice.wav", Self.header(0))
        Self.makeRoom()
    }

    private var now: Double { (Date().timeIntervalSince(began) * 1000).rounded() / 1000 }

    public func write(_ event: String, _ fields: [String: Any] = [:], picture: Data? = nil) {
        var o = fields
        o["event"] = event
        o["t"] = now
        film?.awake()
        queue.async { [self] in
            guard open else { return }
            if let picture {
                pictures += 1
                let name = String(format: "seen-%03d.jpg", pictures)
                try? picture.write(to: folder.appendingPathComponent(name))
                o["picture"] = name
            }
            guard var d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
            d.append(10)
            try? log.write(contentsOf: d)
        }
    }

    /// 16 kHz mono, exactly what the app listened to, so a replay hears the same.
    public func hear(_ s: [Float]) {
        let end = Int(now * 16_000)
        queue.async { [self] in
            guard open, !full else { return }
            // Changing headphones leaves a gap. Fill it, so the sound stays in step with the log.
            let gap = end - s.count - samples
            var out = gap > (samples == 0 ? 0 : 4_800) ? [Int16](repeating: 0, count: gap) : []
            out += s.map { Int16(max(-1, min(1, $0)) * 32_767) }
            samples += out.count
            try? voice.write(contentsOf: out.withUnsafeBytes { Data($0) })
            // A crash must not make the file unreadable.
            if samples - sized > 80_000 { size(); full = Self.free() < 500_000_000 }
        }
    }

    private func size() {
        sized = samples
        try? voice.seek(toOffset: 0)
        try? voice.write(contentsOf: Self.header(samples))
        _ = try? voice.seekToEnd()
    }

    private static func header(_ samples: Int) -> Data {
        var d = Data()
        func text(_ s: String) { d.append(contentsOf: s.utf8) }
        func n32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func n16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        text("RIFF"); n32(36 + samples * 2); text("WAVEfmt "); n32(16); n16(1); n16(1); n32(16_000); n32(32_000); n16(2); n16(16); text("data"); n32(samples * 2)
        return d
    }

    // MARK: Film

    /// Starts filming without holding anything up.
    public func startFilm() async {
        guard Self.free() > Self.freeNeeded else { return write("no film", ["why": "less than \(Self.freeNeeded / 1_000_000_000).5 GB free"]) }
        do {
            let f = try await Film(folder.appendingPathComponent("screen.mp4")) { [weak self] why in self?.write("film ended", ["why": why]) }
            guard queue.sync(execute: { open }) else { return await f.finish() }
            film = f
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appendingPathComponent("screen.mp4").path)
            write("film", ["start": ((f.began.timeIntervalSince(began)) * 1000).rounded() / 1000])
        } catch { write("no film", ["why": error.localizedDescription]) }
    }

    public func finish() async {
        await film?.finish()
        film = nil
        write("end")
        queue.sync {
            guard open else { return }
            size()
            open = false
            try? log.close()
            try? voice.close()
        }
    }

    // MARK: Room

    private static func free() -> Int { (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage).flatMap { Int($0) } ?? 0 }
    private static func size(_ u: URL) -> Int { (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }

    static func makeRoom(in root: URL = folder, budget: Int = budget) {
        let fm = FileManager.default
        func files(_ s: URL) -> [URL] { (try? fm.contentsOfDirectory(at: s, includingPropertiesForKeys: [.fileSizeKey])) ?? [] }
        let oldest = Array(Session.all(in: root).reversed())
        var used = 0
        for s in oldest { for f in files(s) { used += size(f) } }
        for s in oldest { for f in files(s) where used > budget && f.pathExtension == "mp4" { used -= size(f); try? fm.removeItem(at: f) } }
        for s in oldest.dropLast() where used > budget { for f in files(s) { used -= size(f) }; try? fm.removeItem(at: s) }
    }
}
