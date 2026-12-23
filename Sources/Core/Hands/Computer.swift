import AppKit
import ApplicationServices

struct ToolError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ d: String) { description = d }
    var errorDescription: String? { description }
}

/// One action from the model. Every field is general purpose, nothing here knows about specific apps.
public struct Step: Sendable, Equatable {
    public var kind = ""
    public var id: Int?, toID: Int?
    public var x: Double?, y: Double?, toX: Double?, toY: Double?
    public var text: String?
    public var app: String?
    public var clear = false, show = false
    public var button: String?, direction: String?
    public var count = 1
    public var amount: Double?

    public init?(_ d: [String: Any]) {
        guard let k = d["do"] as? String else { return nil }
        func num(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue ?? (d[k] as? String).flatMap(Double.init) }
        kind = k
        id = num("id").map { Int($0) }; toID = num("to_id").map { Int($0) }
        x = num("x"); y = num("y"); toX = num("to_x"); toY = num("to_y")
        text = d["text"] as? String ?? (d["text"] as? NSNumber)?.stringValue
        app = d["app"] as? String
        clear = d["clear"] as? Bool ?? false; show = d["show"] as? Bool ?? false
        button = d["button"] as? String; direction = d["direction"] as? String
        count = max(1, min(3, Int(num("count") ?? 1)))
        amount = num("amount")
    }
}

public struct Screen: Sendable {
    public var text: String
    public var jpeg: Data?
    public var controls = 0
    /// The app, and the web page's host if there is one. Notes are kept under these names.
    public var app = ""
    public var site: String?
    /// Whether everything was listed, not only the changes.
    public var full = true
}

/// Sees and operates apps in the background. The user's own pointer and front window stay untouched
/// unless a step asks to show something. Call from one queue only.
public final class Computer: @unchecked Sendable {
    final class Session {
        let app: NSRunningApplication
        let ax: AXUIElement
        var snap: ScreenSnapshot?
        var ids: [String: Int] = [:]
        var byID: [Int: ScreenItem] = [:]
        /// Controls further down the page, from reading all of it.
        var beyond: [Int: ScreenItem] = [:]
        lazy var menus: String? = MenuMap.read(ax)
        var window: String?
        var shotOrigin: CGPoint?
        var shotScale: CGFloat = 1
        init(_ app: NSRunningApplication) {
            self.app = app
            ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 1.5)
            AppTraits.wakeAccessibility(app, element: ax)
        }
        var name: String { app.localizedName ?? app.bundleIdentifier ?? "app" }
    }

    private var sessions: [pid_t: Session] = [:]
    private var current: Session?
    private var nextID = 1
    private let capturer = WindowCapturer()
    public var allowShow = true
    /// When set, only these apps can be seen or touched. Tests use it so they can never reach private apps.
    public var fence: Set<String>?
    public var onStep: (@Sendable (String) -> Void)?

    public init() { capturer.prewarm() }

    // MARK: Apps

    private static var regular: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy != .prohibited && !$0.isTerminated && $0.processIdentifier != getpid()
        }
    }

    public static let installed: [String: URL] = {
        var out: [String: URL] = [:]
        let fm = FileManager.default
        let roots = ["/System/Applications", "/System/Applications/Utilities", "/System/Library/CoreServices/Applications",
                     "/Applications", "/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        for root in roots {
            for item in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                let url = URL(fileURLWithPath: root).appendingPathComponent(item)
                if item.hasSuffix(".app") { out[String(item.dropLast(4))] = url; continue }
                guard !item.hasPrefix("."), url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                for sub in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] where sub.hasSuffix(".app") {
                    out[String(sub.dropLast(4))] = url.appendingPathComponent(sub)
                }
            }
        }
        out["Finder"] = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        return out
    }()

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    /// Localized names too, so "Rechner" finds Calculator on a German Mac.
    private static func findInstalled(_ q: String) -> [(String, URL)] {
        let f = fold(q)
        let all = installed.flatMap { name, url -> [(String, String, URL)] in
            let shown = fold(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
            return [(name, fold(name), url), (name, shown, url)]
        }
        for test: (String) -> Bool in [{ $0 == f }, { $0.hasPrefix(f) }, { $0.contains(f) }] {
            var seen = Set<String>()
            let hits = all.filter { test($0.1) && seen.insert($0.0).inserted }.map { ($0.0, $0.2) }
            if !hits.isEmpty { return hits }
        }
        return []
    }

    private func check(_ app: NSRunningApplication) throws {
        guard let fence, !fence.contains(app.localizedName ?? "") else { return }
        throw ToolError("\(app.localizedName ?? "That app") is off limits in this session. Only \(fence.sorted().joined(separator: ", ")) can be used.")
    }

    private func session(_ app: NSRunningApplication) throws -> Session {
        try check(app)
        if let s = sessions[app.processIdentifier], !s.app.isTerminated { return s }
        let s = Session(app)
        sessions[app.processIdentifier] = s
        return s
    }

    private func running(_ name: String) -> NSRunningApplication? {
        let f = Self.fold(name)
        let apps = Self.regular.sorted { ($0.activationPolicy == .regular ? 0 : 1) < ($1.activationPolicy == .regular ? 0 : 1) }
        return apps.first { Self.fold($0.localizedName ?? "") == f || $0.bundleIdentifier?.lowercased() == name.lowercased()
            || Self.fold($0.bundleURL?.deletingPathExtension().lastPathComponent ?? "") == f }
    }

    /// Start from what the user is looking at.
    public func follow(_ name: String? = nil) throws {
        if let name {
            guard let app = running(name) else { throw ToolError("\(name) isn't running.") }
            current = try session(app)
        } else if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() { current = try session(app) }
    }

    private func open(_ target: String, with appName: String?, show: Bool) throws -> String {
        let config = NSWorkspace.OpenConfiguration()
        let front = show && allowShow
        config.activates = front
        config.addsToRecentItems = false
        let trimmed = target.trimmingCharacters(in: .whitespaces)
        var url: URL?
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url!.path) else { throw ToolError("No file or folder at \(trimmed).") }
        } else if trimmed.contains("://") || trimmed.hasPrefix("mailto:") {
            url = URL(string: trimmed)
            guard let scheme = url?.scheme?.lowercased(), ["http", "https", "mailto", "x-apple.systempreferences"].contains(scheme) else {
                throw ToolError("Only web, mail and System Settings links can be opened.")
            }
        } else if running(trimmed) == nil, Self.findInstalled(trimmed).isEmpty, trimmed.contains("."), !trimmed.contains(" ") {
            url = URL(string: "https://" + trimmed)
        }

        func appURL(_ name: String) throws -> URL {
            if let r = running(name)?.bundleURL { return r }
            let hits = Self.findInstalled(name)
            if hits.count == 1 || hits.first.map({ Self.fold($0.0) == Self.fold(name) }) == true { return hits[0].1 }
            if hits.isEmpty { throw ToolError("No app called “\(name)” is installed. Check the installed apps list for a similar name.") }
            throw ToolError("Several apps match “\(name)”: \(hits.prefix(8).map(\.0).joined(separator: ", ")). Use one full name.")
        }

        if let fence {
            let name = try url == nil ? appURL(trimmed).deletingPathExtension().lastPathComponent : appName ?? ""
            guard fence.contains(name) else { throw ToolError("Only \(fence.sorted().joined(separator: ", ")) can be used in this session. Open links with app set.") }
        }
        // Already open with a window: switch to it without waiting for macOS to report back.
        if url == nil, let r = running(trimmed), r.isFinishedLaunching {
            let s = try session(r)
            s.window = nil
            if chooseWindow(s) != nil {
                current = s
                if front { NSWorkspace.shared.openApplication(at: try appURL(trimmed), configuration: config) }
                return "Opened \(s.name)\(front ? " and brought it to the front" : "")."
            }
        }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var app: NSRunningApplication?
        nonisolated(unsafe) var failure: Error?
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { app = $0; failure = $1; done.signal() }
        if let url, let appName {
            NSWorkspace.shared.open([url], withApplicationAt: try appURL(appName), configuration: config, completionHandler: finish)
        } else if let url {
            NSWorkspace.shared.open(url, configuration: config, completionHandler: finish)
        } else {
            NSWorkspace.shared.openApplication(at: try appURL(trimmed), configuration: config, completionHandler: finish)
        }
        guard done.wait(timeout: .now() + 12) == .success else { throw ToolError("Opening \(trimmed) timed out.") }
        guard let app else { throw ToolError("Couldn't open \(trimmed): \(failure?.localizedDescription ?? "unknown error").") }
        let s = try session(app)
        s.window = nil
        current = s
        let limit = Date().addingTimeInterval(6)
        while Date() < limit, chooseWindow(s) == nil { usleep(50_000) }
        if front { app.activate() }
        return "Opened \(url == nil ? s.name : "\(trimmed) in \(s.name)")\(front ? " and brought it to the front" : "")."
    }

    // MARK: Looking

    private func windows(_ s: Session) -> [AXUIElement] {
        AX.elements(s.ax, kAXWindowsAttribute).filter { ["AXWindow", "AXSheet", "AXDrawer"].contains(AX.string(AX.attribute($0, kAXRoleAttribute)) ?? "") }
    }

    private func chooseWindow(_ s: Session) -> AXUIElement? {
        let all = windows(s)
        if let want = s.window {
            if let hit = all.first(where: { (AX.string(AX.attribute($0, kAXTitleAttribute)) ?? "").localizedCaseInsensitiveContains(want) }) { return hit }
            s.window = nil
        }
        return [kAXFocusedWindowAttribute, kAXMainWindowAttribute].lazy.compactMap { AX.element(s.ax, $0) }
            .first { ["AXWindow", "AXSheet"].contains(AX.string(AX.attribute($0, kAXRoleAttribute)) ?? "") } ?? all.first
    }

    private func read(_ s: Session) -> ScreenSnapshot { ScreenReader.read(app: s.ax, window: chooseWindow(s)) }

    /// Wait for the controls to settle, so the model never sees a half-drawn result.
    /// Moving text doesn't hold it up. A page that is still loading does.
    private func settle(_ s: Session, limit: TimeInterval) -> ScreenSnapshot {
        let before = s.snap?.signature, start = Date()
        usleep(20_000)
        var last = read(s)
        while true {
            let spent = Date().timeIntervalSince(start)
            if spent > limit { return last }
            usleep(25_000)
            let next = read(s)
            let loading = next.page.flatMap { AX.bool(AX.attribute($0, "AXLoaded")) } == false
            // Give an action a moment to show an effect before reporting that nothing happened.
            if next.shape == last.shape, next.controls > 0, !loading, next.signature != before || spent > 0.3 { return next }
            last = next
        }
    }

    /// Where the text doesn't say what sets parts of a grid apart, their colour does.
    private func colour(_ s: Session, _ snap: inout ScreenSnapshot) {
        let grids = Dictionary(grouping: snap.items.indices.filter { snap.items[$0].grid != nil }, by: { snap.items[$0].grid! })
        // Only for real grids of alike things. The keys of a calculator all have names of their own.
        let plain = grids.values.filter { g in
            guard g.count >= 20, g.allSatisfy({ snap.items[$0].marks.isEmpty }) else { return false }
            let names = g.prefix(10).compactMap { cell(snap.items[$0], snap)?.name }, (head, tail) = GridText.shared(names)
            return names.allSatisfy(\.isEmpty) || head.count + tail.count >= 3 || names.allSatisfy { Int($0) != nil }
        }
        guard !plain.isEmpty, let id = snap.windowID, let w = snap.frame, CGPreflightScreenCaptureAccess(),
              let shot = try? capturer.capture(windowID: id, frame: w, maxDimension: 2400, quality: 0.3, patience: 0.8), let px = Pixels(shot.image) else { return }
        for g in plain {
            let names = g.map { i -> String? in
                guard let f = snap.items[i].frame else { return nil }
                return px.colour(CGRect(x: (f.minX - w.minX) * shot.scale, y: (f.minY - w.minY) * shot.scale, width: f.width * shot.scale, height: f.height * shot.scale))
            }
            let kinds = Set(names.compactMap { $0 })
            guard (2...7).contains(kinds.count) else { continue }
            for (i, n) in zip(g, names) { if let n { snap.items[i].marks = [n] } }
        }
    }

    private func adopt(_ s: Session, _ snap: ScreenSnapshot) -> (ScreenSnapshot, old: ScreenSnapshot?) {
        let old = s.snap?.windowID == snap.windowID ? s.snap : nil
        if old == nil { s.ids = [:] }
        var out = snap
        colour(s, &out)
        var ids: [String: Int] = [:]
        s.byID = [:]
        for i in out.items.indices where out.items[i].numbered {
            let id = s.ids[out.items[i].key] ?? { defer { nextID += 1 }; return nextID }()
            out.items[i].id = id
            ids[out.items[i].key] = id
            s.byID[id] = out.items[i]
        }
        // Remember controls that vanished for a moment, so they keep their number when they return.
        s.ids.merge(ids) { _, new in new }
        s.snap = out
        return (out, old)
    }

    static let pictureSize: CGFloat = 1200
    /// Picture pixels per point when the whole window is shown.
    private func scale(_ w: CGRect) -> CGFloat { min(1, Self.pictureSize / max(w.width, w.height, 1)) }

    private func line(_ i: ScreenItem, _ snap: ScreenSnapshot) -> String {
        var s = String(repeating: " ", count: min(i.depth, 6)) + (i.numbered ? "[\(i.id)] " : "") + i.shown
        if let p = i.spot, let w = snap.frame { s += " @\(Int(p.x * w.width * scale(w))),\(Int(p.y * w.height * scale(w)))" }
        return s
    }

    private func cell(_ i: ScreenItem, _ snap: ScreenSnapshot) -> GridText.Cell? {
        guard let p = i.spot, let w = snap.frame else { return nil }
        // The name is what's in quotes. Anything after it, such as "= on" or "[selected]", stays with the entry.
        let parts = i.text.components(separatedBy: "\"")
        let name = parts.count > 2 ? parts[1] : "", rest = parts.count > 2 ? parts[2...].joined(separator: "\"") : ""
        return .init(id: i.id, name: name, extra: rest.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: ""), marks: i.marks,
                     x: Int(p.x * w.width * scale(w)), y: Int(p.y * w.height * scale(w)))
    }

    /// Says which part of the window the next lines belong to. In a browser that keeps its own controls apart from the page.
    private func heading(_ pane: String, _ s: Session, _ snap: ScreenSnapshot) -> String {
        if pane.hasPrefix("web page") { return "— " + pane + (pane == "web page" ? snap.site.map { " \"\($0.title)\" at \($0.url)" } ?? "" : "") + " —" }
        if snap.site != nil { return "— \(s.name)'s own controls\(pane.isEmpty ? "" : ", " + pane) —" }
        return "— \(pane.isEmpty ? "window" : pane) —"
    }

    private func listing(_ items: [ScreenItem], marks: [String]? = nil, _ s: Session, _ snap: ScreenSnapshot) -> [String] {
        var out: [String] = [], pane: String?, drawn = Set<Int>()
        for (n, i) in items.enumerated() {
            if let g = i.grid, marks == nil {
                if drawn.contains(g) { continue }
                if let rows = GridText.lines(items.filter { $0.grid == g }.compactMap { cell($0, snap) }) {
                    drawn.insert(g)
                    if i.pane != pane { out.append(heading(i.pane, s, snap)); pane = i.pane }
                    out += rows
                    continue
                }
            }
            if i.pane != pane {
                if pane != nil || !i.pane.isEmpty || snap.site != nil { out.append(heading(i.pane, s, snap)) }
                pane = i.pane
            }
            out.append((marks.map { $0[n] } ?? "") + line(i, snap))
        }
        return out
    }

    private func describe(_ s: Session, _ snap: ScreenSnapshot, old: ScreenSnapshot?) -> (text: String, full: Bool) {
        var head = "App: \(s.name)"
        if let t = snap.title, !t.isEmpty { head += " · window \"\(t)\"" } else if snap.windowID == nil { head += " · no open window (menus still work)" }
        let others = windows(s).compactMap { AX.string(AX.attribute($0, kAXTitleAttribute)) }.filter { $0 != snap.title && !$0.isEmpty }
        if !others.isEmpty { head += "\nOther windows: " + others.prefix(6).map { "\"\($0)\"" }.joined(separator: ", ") }
        if let w = snap.frame, snap.items.contains(where: { $0.spot != nil }) {
            head += "\n@x,y is where something is. The window is \(Int(w.width * scale(w))) wide and \(Int(w.height * scale(w))) high. Words in {braces} and after a grid entry's number set some of them apart."
        }
        var foot = ""
        if snap.hidden > 0 { foot += "\n(\(snap.hidden) more items are scrolled out of view. look with whole reads them all without scrolling)" }
        if snap.truncated { foot += "\n(long page, only the first part is listed)" }
        if let t = snap.selectedText { foot += "\nSelected text: \"\(t)\"" }

        // A different page is a new screen, not a change to the old one.
        if let old, old.site?.url == snap.site?.url {
            let before = Dictionary(old.items.map { ($0.key, $0.shown) }, uniquingKeysWith: { a, _ in a })
            let now = Set(snap.items.map(\.key))
            let changed = snap.items.filter { before[$0.key] != $0.shown }
            let gone = old.items.filter { !now.contains($0.key) }
            if changed.isEmpty, gone.isEmpty {
                // The same result as before still is the result, so show it.
                let texts = snap.items.filter { !$0.numbered || $0.text.contains(" = ") }.prefix(40).map { line($0, snap) }
                return (head + "\nNothing looks different from before." + (texts.isEmpty ? "" : " Text on screen now:\n" + texts.joined(separator: "\n")) + foot, false)
            }
            if changed.count + gone.count < max(14, snap.items.count / 2) {
                var lines = listing(changed, marks: changed.map { before[$0.key] == nil ? "+ " : "~ " }, s, snap)
                if !gone.isEmpty { lines.append("- gone: " + gone.prefix(12).map { $0.numbered ? "[\($0.id)] \($0.text)" : $0.text }.joined(separator: "; ") + (gone.count > 12 ? "; and \(gone.count - 12) more" : "")) }
                return (head + "\nWhat changed (everything else and all other numbers are the same):\n" + lines.joined(separator: "\n") + foot, false)
            }
        }
        return (head + "\n" + listing(snap.items, s, snap).joined(separator: "\n") + foot, true)
    }

    private func shoot(_ s: Session, _ snap: ScreenSnapshot, area: CGRect? = nil) -> Data? {
        guard let id = snap.windowID, let frame = snap.frame,
              let shot = try? capturer.capture(windowID: id, frame: frame, area: area, maxDimension: Self.pictureSize, quality: area == nil ? 0.6 : 0.7) else {
            s.shotOrigin = nil
            return nil
        }
        s.shotOrigin = (area ?? frame).origin
        s.shotScale = area.map { CGFloat(shot.pixelWidth) / $0.width } ?? shot.scale
        return shot.jpeg
    }

    private func screen(_ s: Session, _ snap: ScreenSnapshot, _ text: String, jpeg: Data?, full: Bool) -> Screen {
        Screen(text: text, jpeg: jpeg, controls: snap.controls, app: s.name, site: snap.site?.host, full: full)
    }

    public struct Looking: Sendable {
        public var app: String?, window: String?
        public var picture = false
        /// List everything again instead of only the changes.
        public var fresh = false
        /// A part of the window to enlarge, in picture pixels: x, y, width, height.
        public var area: [Double]?
        /// Read everything on the page, also what's scrolled out of view.
        public var whole = false
        public var find: String?
        public init(app: String? = nil, window: String? = nil, picture: Bool = false, fresh: Bool = false, area: [Double]? = nil, whole: Bool = false, find: String? = nil) {
            self.app = app; self.window = window; self.picture = picture; self.fresh = fresh; self.area = area; self.whole = whole; self.find = find
        }
    }

    /// What's on screen now.
    public func look(_ o: Looking = Looking()) throws -> Screen {
        guard AXIsProcessTrusted() else { throw ToolError("Screendive needs Accessibility access in System Settings.") }
        if let name = o.app {
            guard let app = running(name) else { throw ToolError("\(name) isn't running. Use the open step first.") }
            let s = try session(app)
            if s !== current { current = s; s.window = nil }
        }
        if current == nil || current?.app.isTerminated == true { try follow() }
        guard let s = current else { throw ToolError("No app is open.") }
        if let window = o.window { s.window = window }
        // A page that has just been asked for its accessibility tree needs a moment to build it.
        var snap = read(s)
        if s.snap == nil, AppTraits.isChromium(s.app) {
            let limit = Date().addingTimeInterval(2.5)
            while snap.controls < 15, Date() < limit { usleep(120_000); snap = read(s) }
        }
        let (now, old) = adopt(s, snap)
        if o.whole || o.find != nil { return screen(s, now, wholePage(s, find: o.find), jpeg: nil, full: false) }
        if let a = o.area, a.count == 4, let w = now.frame { return closeUp(s, now, a, w) }
        let (text, full) = describe(s, now, old: o.fresh ? nil : old)
        let jpeg = o.picture ? shoot(s, now) : nil
        return screen(s, now, text + (jpeg != nil ? Self.pictured : o.picture ? "\n(No picture available for this window.)" : ""), jpeg: jpeg, full: full)
    }

    private static let pictured = "\nThe attached picture shows this window. x and y are its pixels. Too small to read? look with area enlarges a part."

    /// Everything on the page in one go, so nobody has to scroll through it.
    private func wholePage(_ s: Session, find: String?) -> String {
        var snap = ScreenReader.read(app: s.ax, window: chooseWindow(s), whole: true)
        s.beyond = [:]
        for i in snap.items.indices where snap.items[i].numbered {
            let id = s.ids[snap.items[i].key] ?? { defer { nextID += 1 }; return nextID }()
            s.ids[snap.items[i].key] = id
            snap.items[i].id = id
            s.beyond[id] = snap.items[i]
        }
        var items = snap.items
        // In a browser, the page is what counts.
        if snap.site != nil { items = items.filter { $0.pane.hasPrefix("web page") } }
        var note = "The whole page, including what's scrolled out of view. Its numbers can be clicked without scrolling."
        if let find, !find.isEmpty {
            let words = find.lowercased().components(separatedBy: CharacterSet(charactersIn: "|,")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var keep = Set<Int>()
            for (n, i) in items.enumerated() where words.contains(where: i.shown.lowercased().contains) { keep.formUnion(max(0, n - 3)...min(items.count - 1, n + 4)) }
            note = keep.isEmpty ? "“\(find)” isn't anywhere on this page." : "The places on this page that mention “\(find)”:"
            items = keep.sorted().map { items[$0] }
        }
        let text = "App: \(s.name)\n" + note + "\n" + listing(items, s, snap).joined(separator: "\n")
        return text.count > 30_000 ? String(text.prefix(30_000)) + "\n(cut here. Use find to look for the rest)" : text
    }

    private func closeUp(_ s: Session, _ snap: ScreenSnapshot, _ a: [Double], _ w: CGRect) -> Screen {
        let k = Double(scale(w))
        let area = CGRect(x: w.minX + a[0] / k, y: w.minY + a[1] / k, width: max(60, a[2] / k), height: max(60, a[3] / k)).intersection(w)
        guard !area.isNull, area.width > 20, let jpeg = shoot(s, snap, area: area) else {
            return screen(s, snap, "That part couldn't be pictured. area is [x, y, width, height] in pixels of the whole window's picture.", jpeg: nil, full: false)
        }
        let inside = snap.items.filter { i in i.numbered && i.frame.map { area.contains(CGPoint(x: $0.midX, y: $0.midY)) } == true }.prefix(260)
        let list = inside.map { "[\($0.id)] \($0.shown) at \(Int(($0.frame!.midX - area.minX) * s.shotScale)),\(Int(($0.frame!.midY - area.minY) * s.shotScale))" }
        return screen(s, snap, "App: \(s.name)\nThe attached picture is a close-up. x and y in a click now count in this picture. The controls in it, with their place in this picture:\n" + list.joined(separator: "\n"), jpeg: jpeg, full: false)
    }

    /// Wakes the front app's accessibility tree while the user is still talking.
    public func glance() {
        try? follow()
        if let s = current, s.snap == nil { _ = read(s); _ = s.menus }
    }

    /// The commands of the app in use, from its menu bar.
    public func menus() -> String? { current?.menus }

    /// What macOS knows about the user's setup.
    public static func defaults() -> String {
        func app(_ link: String) -> String? {
            URL(string: link).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }?.deletingPathExtension().lastPathComponent
        }
        return [("browser", app("https://example.com")), ("mail app", app("mailto:a@example.com"))].compactMap { k, v in v.map { "\(k): \($0)" } }.joined(separator: ", ")
    }

    /// Everything open right now, in one line each.
    public func surroundings() -> String {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return Self.regular.filter { a in a.activationPolicy == .regular && fence.map { $0.contains(a.localizedName ?? "") } != false }
            .map { ($0.localizedName ?? "?") + ($0.processIdentifier == front ? " (in front)" : "") }.sorted().joined(separator: ", ")
    }

    // MARK: Acting

    private func item(_ id: Int) throws -> (Session, ScreenItem) {
        if let s = current, let i = s.byID[id] { return (s, i) }
        if let s = current, let i = s.beyond[id] { return (s, i) }
        for s in sessions.values { if let i = s.byID[id], !s.app.isTerminated { current = s; return (s, i) } }
        throw ToolError("There is no [\(id)] on screen now.")
    }

    private func center(_ i: ScreenItem) throws -> CGPoint {
        guard let f = AX.frame(i.element), f.width > 0, f.height > 0 else { throw ToolError("[\(i.id)] is no longer visible.") }
        return CGPoint(x: f.midX, y: f.midY)
    }

    private func point(_ s: Session, _ x: Double, _ y: Double) throws -> CGPoint {
        guard let o = s.shotOrigin else { throw ToolError("x and y need a current picture. Call look with picture first.") }
        return CGPoint(x: o.x + x / s.shotScale, y: o.y + y / s.shotScale)
    }

    private func target(_ s: Session) throws -> InputTarget {
        let win = chooseWindow(s)
        let id = win.flatMap(AX.windowID)
        // Lets the window accept keys and clicks without coming to the front.
        if let id { KeyWindow.makeKey(pid: s.app.processIdentifier, windowID: id) }
        return InputTarget(pid: s.app.processIdentifier, windowID: id, foreground: false, observedFrame: nil)
    }

    private func cursor(_ p: CGPoint, _ s: Session, _ e: GhostCursor.Effect) {
        let w = s.snap?.windowID
        DispatchQueue.main.async { MainActor.assumeIsolated { GhostCursor.shared.move(to: p, aboveWindow: w, effect: e) } }
    }

    private func short(_ i: ScreenItem) -> String { "[\(i.id)] \(i.text.prefix(70))" }

    private func guardSecret(_ s: Session, _ el: AXUIElement?) throws {
        guard let f = el ?? AX.element(s.ax, kAXFocusedUIElementAttribute) else { return }
        if AX.string(AX.attribute(f, kAXSubroleAttribute)) == "AXSecureTextField" {
            throw ToolError("That's a password field. Ask the user to fill it in.")
        }
    }

    /// Runs one step and says what happened. Throws with a reason the model can act on.
    public func perform(_ step: Step) throws -> String {
        if step.kind == "open" { return try open(step.text ?? step.app ?? "", with: step.text == nil ? nil : step.app, show: step.show) }
        if let name = step.app {
            guard let app = running(name) else { throw ToolError("\(name) isn't running. Open it first.") }
            current = try session(app)
        }
        if step.kind == "wait" {
            usleep(UInt32(max(0.1, min(5, step.amount ?? 1)) * 1_000_000))
            return "Waited."
        }
        if current == nil { try follow() }
        guard var s = current, !s.app.isTerminated else { throw ToolError("The app has quit.") }

        switch step.kind {
        case "click":
            let button: CGMouseButton = step.button == "right" ? .right : .left
            let effect: GhostCursor.Effect = button == .right ? .rightClick : step.count > 1 ? .doubleClick : .click
            guard let id = step.id else {
                guard let x = step.x, let y = step.y else { throw ToolError("click needs an id, or x and y.") }
                let p = try point(s, x, y)
                cursor(p, s, effect)
                try Input.click(at: p, button: button, count: step.count, target: target(s))
                return "Clicked at \(Int(x)),\(Int(y))."
            }
            let i: ScreenItem
            (s, i) = try item(id)
            if AX.bool(AX.attribute(i.element, kAXEnabledAttribute)) == false { throw ToolError("\(short(i)) is disabled.") }
            let isField = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(i.role)
            if let p = try? center(i) { cursor(p, s, effect) }
            if !isField, step.count == 1 {
                let wanted = button == .right ? kAXShowMenuAction : kAXPressAction
                if AX.actions(i.element).contains(wanted) {
                    let e = AXUIElementPerformAction(i.element, wanted as CFString)
                    // A menu that opens keeps the call waiting, which macOS reports as "cannot complete".
                    if e == .success || e == .cannotComplete { return "Clicked \(short(i))." }
                    if e == .invalidUIElement { throw ToolError("\(short(i)): \(AX.errorDescription(e)).") }
                }
            }
            let t = try target(s)
            if isField { AXUIElementSetAttributeValue(i.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
            if ["AXRow", "AXOutlineRow"].contains(i.role), step.count == 1, button == .left, AX.isSettable(i.element, kAXSelectedAttribute),
               AXUIElementSetAttributeValue(i.element, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return "Selected \(short(i))."
            }
            try Input.click(at: center(i), button: button, count: step.count, target: t)
            return "\(step.count > 1 ? "Double-clicked" : button == .right ? "Right-clicked" : "Clicked") \(short(i))."

        case "type":
            // Line breaks are shown to the model as ⏎, and it sometimes types them back that way.
            guard let text = step.text?.replacingOccurrences(of: "⏎", with: "\n"), !text.isEmpty else { throw ToolError("type needs text.") }
            var field: AXUIElement?
            if let id = step.id {
                let i: ScreenItem
                (s, i) = try item(id)
                field = i.element
                if let p = try? center(i) { cursor(p, s, .type) }
            }
            let t = try target(s)
            if let field {
                try guardSecret(s, field)
                if AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) != .success,
                   let f = AX.frame(field) {
                    try Input.click(at: CGPoint(x: f.midX, y: f.midY), button: .left, count: 1, target: t)
                }
                usleep(25_000)
            }
            try guardSecret(s, nil)
            if step.clear { try Input.press("cmd+a", target: t); usleep(15_000) }
            let focused = field ?? AX.element(s.ax, kAXFocusedUIElementAttribute)
            let role = focused.flatMap { AX.string(AX.attribute($0, kAXRoleAttribute)) } ?? ""
            let isText = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"].contains(role)
            try Input.type(text, target: t, singly: !isText)
            return "Typed \"\(text.prefix(60))\(text.count > 60 ? "…" : "")\"."

        case "key":
            guard let keys = step.text, !keys.isEmpty else { throw ToolError("key needs text such as \"cmd+l\" or \"return\".") }
            let t = try target(s)
            for _ in 0..<step.count {
                for chord in keys.split(separator: " ").map(String.init) { try Input.press(chord, target: t); usleep(15_000) }
            }
            return "Pressed \(keys)\(step.count > 1 ? " \(step.count) times" : "")."

        case "menu":
            return try menu(s, step.text ?? "")

        case "scroll":
            return try scroll(&s, step)

        case "drag":
            var a: CGPoint, b: CGPoint
            if let id = step.id { let i: ScreenItem; (s, i) = try item(id); a = try center(i) }
            else if let x = step.x, let y = step.y { a = try point(s, x, y) } else { throw ToolError("drag needs a start: id, or x and y.") }
            if let id = step.toID { b = try center(try item(id).1) }
            else if let x = step.toX, let y = step.toY { b = try point(s, x, y) } else { throw ToolError("drag needs an end: to_id, or to_x and to_y.") }
            cursor(a, s, .drag(to: b))
            try Input.drag(from: a, to: b, target: target(s))
            return "Dragged."

        default:
            throw ToolError("Unknown step “\(step.kind)”. Use open, click, type, key, menu, scroll, drag or wait.")
        }
    }

    /// Chooses a menu command by its path. Works in the background without opening the menu on screen.
    private func menu(_ s: Session, _ path: String) throws -> String {
        guard let bar = AX.element(s.ax, kAXMenuBarAttribute) else { throw ToolError("\(s.name) has no menus.") }
        let parts = path.components(separatedBy: CharacterSet(charactersIn: ">›→")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func title(_ e: AXUIElement) -> String { AX.string(AX.attribute(e, kAXTitleAttribute)) ?? "" }
        func fold(_ t: String) -> String { t.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespaces) }
        func list(_ e: [AXUIElement]) -> String { e.map(title).filter { !$0.isEmpty }.prefix(45).joined(separator: ", ") }
        var level = AX.elements(bar, kAXChildrenAttribute)
        guard !parts.isEmpty else { throw ToolError("Menus: " + list(level)) }
        var hit: AXUIElement?
        for (n, part) in parts.enumerated() {
            guard let next = level.first(where: { fold(title($0)) == fold(part) }) ?? level.first(where: { fold(title($0)).hasPrefix(fold(part)) }) else {
                throw ToolError("No “\(part)” in that menu. It has: \(list(level)).")
            }
            hit = next
            if n < parts.count - 1 || AX.elements(next, kAXChildrenAttribute).first.map({ AX.string(AX.attribute($0, kAXRoleAttribute)) == "AXMenu" }) == true {
                level = AX.elements(next, kAXChildrenAttribute).flatMap { AX.elements($0, kAXChildrenAttribute) }
                if n == parts.count - 1 { throw ToolError("“\(part)” is a submenu with: \(list(level)).") }
            }
        }
        guard let hit else { throw ToolError("Menu not found.") }
        if AX.bool(AX.attribute(hit, kAXEnabledAttribute)) == false { throw ToolError("“\(path)” is greyed out right now.") }
        _ = try target(s)
        let e = AXUIElementPerformAction(hit, kAXPressAction as CFString)
        guard e == .success || e == .cannotComplete else { throw ToolError("“\(path)” didn't work: \(AX.errorDescription(e)).") }
        return "Chose \(path)."
    }

    private func scroll(_ s: inout Session, _ step: Step) throws -> String {
        let dir = step.direction ?? "down", pages = max(0.1, min(30, step.amount ?? 1))
        var p = s.snap?.frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero
        var anchor: AXUIElement?
        if let id = step.id { let i: ScreenItem; (s, i) = try item(id); p = try center(i); anchor = i.element }
        else if let x = step.x, let y = step.y { p = try point(s, x, y) }
        if anchor == nil {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(s.ax, Float(p.x), Float(p.y), &hit) == .success { anchor = hit }
        }
        cursor(p, s, .scroll)
        let vertical = dir == "up" || dir == "down", back = dir == "up" || dir == "left"
        // Native scroll views move through their scroll bar, which works in the background.
        var el = anchor
        for _ in 0..<40 {
            guard let e = el else { break }
            if AX.string(AX.attribute(e, kAXRoleAttribute)) == "AXScrollArea",
               let bar = AX.element(e, vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute),
               AX.isSettable(bar, kAXValueAttribute), let now = (AX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
               let f = AX.frame(e) {
                let c = AX.elements(e, kAXContentsAttribute).first.flatMap(AX.frame) ?? f
                let seen = vertical ? f.height : f.width, total = vertical ? c.height : c.width
                let next = min(1, max(0, now + (back ? -1 : 1) * pages * Double(seen * 0.9 / max(total - seen, 1))))
                if next == now { return "Already at the \(back ? "start" : "end"), nothing more to scroll." }
                if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, next as CFNumber) == .success { return "Scrolled \(dir)." }
            }
            el = AX.element(e, kAXParentAttribute)
        }
        let t = try target(s)
        let total = Int32((s.snap?.frame?.height ?? 600) * 0.8 * pages), each = max(1, total / 8) * (back ? 1 : -1)
        for _ in 0..<8 {
            try Input.scroll(at: p, dx: vertical ? 0 : each, dy: vertical ? each : 0, target: t)
            usleep(10_000)
        }
        return "Scrolled \(dir)."
    }

    /// The state after a batch of steps.
    public func result(picture: Bool, fresh: Bool) throws -> Screen {
        guard let s = current else { throw ToolError("No app is open.") }
        let (now, old) = adopt(s, settle(s, limit: 1.2))
        let (text, full) = describe(s, now, old: fresh ? nil : old)
        let jpeg = picture ? shoot(s, now) : nil
        return screen(s, now, text + (jpeg == nil ? "" : Self.pictured), jpeg: jpeg, full: full)
    }
}
