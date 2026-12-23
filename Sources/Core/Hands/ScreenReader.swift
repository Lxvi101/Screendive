import AppKit
import ApplicationServices

/// What kind of app this is, read from its bundle instead of a list of names.
enum AppTraits {
    private static var cache: [String: Bool] = [:]
    private static let lock = NSLock()

    /// Chromium and Electron apps ship renderer helpers inside their bundle.
    static func isChromium(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[url.path] { return hit }
        let frameworks = url.appendingPathComponent("Contents/Frameworks")
        let fm = FileManager.default
        var found = false
        for item in (try? fm.contentsOfDirectory(atPath: frameworks.path)) ?? [] {
            if item.contains("Helper (Renderer)") || item == "Electron Framework.framework" { found = true; break }
            guard item.hasSuffix("Framework.framework") else { continue }
            for sub in ["Helpers", "Versions/Current/Helpers"] {
                let helpers = (try? fm.contentsOfDirectory(atPath: frameworks.appendingPathComponent("\(item)/\(sub)").path)) ?? []
                if helpers.contains(where: { $0.contains("Helper (Renderer)") }) { found = true }
            }
            if found { break }
        }
        cache[url.path] = found
        return found
    }

    /// Browsers and Electron apps hide their page content until an assistive client asks for it.
    static func wakeAccessibility(_ app: NSRunningApplication, element: AXUIElement) {
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if isChromium(app) {
            AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }
}

/// One thing on screen. Controls get a number the model can use. Plain text is only shown.
struct ScreenItem {
    let element: AXUIElement
    let key: String
    let depth: Int
    let role: String
    let text: String
    let frame: CGRect?
    let numbered: Bool
    /// Which part of the window it's in, such as "left side" or "web page".
    var pane = ""
    var classes: [String] = []
    var id = 0
    /// Its place in the window, as part of the width and height. Only set where position carries meaning.
    var spot: CGPoint?
    /// Which grid it's part of, and the words that set it apart from the others there.
    var grid: Int?
    var marks: [String] = []
}

extension ScreenItem {
    var shown: String { marks.isEmpty ? text : text + " {" + marks.joined(separator: " ") + "}" }
}

/// Writes a grid the way it looks: one line per row, in order, with gaps where an aisle is.
/// Two hundred seats fit in ten lines, and neighbours really are next to each other.
enum GridText {
    struct Cell { let id: Int, name: String, extra: String, marks: [String], x: Int, y: Int }

    static func lines(_ cells: [Cell]) -> [String]? {
        guard cells.count >= 12 else { return nil }
        var rows: [[Cell]] = []
        for c in cells.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) {
            if let last = rows.last?.first, abs(last.y - c.y) <= 5 { rows[rows.count - 1].append(c) } else { rows.append([c]) }
        }
        guard rows.count >= 3 else { return nil }
        rows = rows.map { $0.sorted { $0.x < $1.x } }
        let steps = rows.flatMap { r in zip(r, r.dropFirst()).map { $1.x - $0.x } }.sorted()
        let step = steps.isEmpty ? 0 : steps[steps.count / 2]
        let out = rows.map { row -> String in
            let names = row.map(\.name)
            let (head, tail) = shared(names)
            let each = row.enumerated().map { n, c -> String in
                let core = String(c.name.dropFirst(head.count).dropLast(tail.count))
                let gap = n > 0 && step > 0 && c.x - row[n - 1].x > step * 17 / 10 ? "| " : ""
                return gap + (core.isEmpty ? "•" : core) + "[\(c.id)]" + (c.marks.isEmpty ? "" : c.marks.joined(separator: "+")) + c.extra
            }
            let label = head.isEmpty && tail.isEmpty ? "" : " \(head)…\(tail)"
            return " y\(row[0].y) x\(row[0].x)–\(row[row.count - 1].x)\(label): " + each.joined(separator: " ")
        }
        return ["Grid of \(cells.count), one line per row from left to right, | is a gap. Each entry: its name, [number], and what sets it apart."] + out
    }

    /// What all names in a row start and end with, cut at whole words.
    static func shared(_ names: [String]) -> (String, String) {
        guard names.count > 1, let first = names.first else { return ("", "") }
        var head = first, tail = first
        for n in names { head = head.commonPrefix(with: n); while !n.hasSuffix(tail) { tail = String(tail.dropFirst()) } }
        while let l = head.last, l.isLetter || l.isNumber { head.removeLast() }
        while let f = tail.first, f.isLetter || f.isNumber { tail.removeFirst() }
        if names.contains(where: { $0.count < head.count + tail.count }) { tail = "" }
        return (head, tail)
    }
}

struct ScreenSnapshot {
    var items: [ScreenItem] = []
    var title: String?
    var frame: CGRect?
    var windowID: CGWindowID?
    var hidden = 0
    var truncated = false
    var selectedText: String?
    var page: AXUIElement?
    /// Address and title of the web page, if the window shows one.
    var site: (host: String, url: String, title: String)?

    var signature: Int {
        var h = Hasher()
        h.combine(title)
        for i in items { h.combine(i.key); h.combine(i.shown) }
        h.combine(selectedText)
        return h.finalize()
    }
    /// The controls alone. Clocks, timers and counters change the signature but not this.
    var shape: Int {
        var h = Hasher()
        h.combine(title)
        for i in items where i.numbered { h.combine(i.key) }
        return h.finalize()
    }
    /// Names on screen, used to understand speech.
    var controls: Int { items.lazy.filter(\.numbered).count }
}

/// Reads one window the way a person sees it: visible controls with readable names, in order.
enum ScreenReader {
    static var maxItems = 1200
    static var budget: TimeInterval = 1.6

    private static let controls: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox",
        "AXRadioButton", "AXDisclosureTriangle", "AXTabButton", "AXSwitch", "AXToggle", "AXColorWell", "AXDockItem",
    ]
    private static let fields: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSlider", "AXIncrementor", "AXDateField", "AXTimeField",
    ]
    private static let rows: Set<String> = ["AXRow", "AXOutlineRow", "AXCell"]
    private static let clips: Set<String> = ["AXScrollArea", "AXWebArea", "AXWindow", "AXSheet"]
    /// Containers that may carry a click handler in web pages and custom views.
    private static let maybeClickable: Set<String> = ["AXGroup", "AXImage", "AXCell", "AXHeading", "AXUnknown"]
    private static let ignored: Set<String> = ["AXScrollBar", "AXSplitter", "AXGrowArea", "AXRulerMarker", "AXMatte", "AXColumn"]

    private static let opens: Set<String> = ["AXDisclosureTriangle", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXOutlineRow", "AXRow"]

    /// Names a real part of the window, such as a sidebar or a bar. Cards and small groups aren't one.
    static func place(_ r: CGRect, in w: CGRect, inside: CGRect) -> String? {
        guard w.width > 200, w.height > 200, !r.isNull else { return nil }
        let wide = r.width / w.width, tall = r.height / w.height
        guard wide > 0.03, tall > 0.03, tall > 0.6 || wide > 0.5, wide < 0.85 || tall < 0.85 else { return nil }
        // A wrapper around the same thing isn't a new part.
        if abs(r.width - inside.width) < w.width * 0.05, abs(r.height - inside.height) < w.height * 0.05 { return nil }
        let x = (r.midX - w.minX) / w.width, y = (r.midY - w.minY) / w.height
        if tall > 0.6 { return x < 0.34 ? "left side" : x > 0.66 ? "right side" : "middle" }
        let level = y < 0.2 ? "top" : y > 0.8 ? "bottom" : y < 0.45 ? "upper part" : y > 0.6 ? "lower part" : "centre"
        return tall < 0.14 && (y < 0.2 || y > 0.8) ? level + " bar" : level
    }

    /// Adds what a list of names leaves out: where things are when they form a grid, like seats or calendar days,
    /// and what sets some of them apart, like a seat that's marked as taken.
    static func locate(_ snap: inout ScreenSnapshot, whole: Bool = false) {
        guard let w = snap.frame, w.width > 0, w.height > 0 else { return }
        var groups: [String: [Int]] = [:]
        for (i, item) in snap.items.enumerated() where item.numbered {
            guard let f = item.frame else { continue }
            let small = f.width < 70 && f.height < 70
            if small { groups["\(item.role)|\(item.pane)", default: []].append(i) }
            // A control without a name can only be told apart by its place.
            if !item.text.contains("\"") { snap.items[i].spot = CGPoint(x: (f.midX - w.minX) / w.width, y: (f.midY - w.minY) / w.height) }
        }
        for (n, g) in groups.values.enumerated() where g.count >= 12 {
            let rows = Set(g.map { Int(snap.items[$0].frame!.midY / 6) }).count, columns = Set(g.map { Int(snap.items[$0].frame!.midX / 6) }).count
            let isGrid = rows >= 3 && columns >= 3
            var count: [String: Int] = [:]
            for i in g { for c in Set(snap.items[i].classes) { count[c, default: 0] += 1 } }
            // Style names that some have and others don't, and that read like words.
            let telling = Set(count.filter { $0.value * 50 >= g.count && $0.value * 10 <= g.count * 9 && $0.key.range(of: "^[A-Za-z][A-Za-z_-]{2,23}$", options: .regularExpression) != nil }.keys)
            for i in g {
                let f = snap.items[i].frame!
                if isGrid {
                    snap.items[i].spot = CGPoint(x: (f.midX - w.minX) / w.width, y: (f.midY - w.minY) / w.height)
                    snap.items[i].grid = n
                }
                snap.items[i].marks = Array(snap.items[i].classes.filter(telling.contains).prefix(2))
            }
        }
    }

    /// `whole` also reads what's scrolled out of view, with link addresses. Web pages and documents know their full content.
    static func read(app: AXUIElement, window: AXUIElement?, whole: Bool = false) -> ScreenSnapshot {
        var snap = ScreenSnapshot()
        let deadline = Date().addingTimeInterval(whole ? 5 : budget), limit = whole ? 4000 : maxItems
        var area = CGRect.zero, names: [String: Int] = [:]
        var path: [AXUIElement] = [app]
        let focus = AX.element(app, kAXFocusedUIElementAttribute)

        func flat(_ s: String?, _ limit: Int) -> String? {
            guard let s else { return nil }
            let t = s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                .replacingOccurrences(of: "\u{200E}", with: "")
            guard !t.isEmpty else { return nil }
            return t.count > limit ? String(t.prefix(limit)) + "…" : t
        }

        /// Text inside an unnamed control, such as a link that wraps a paragraph.
        func innerText(_ el: AXUIElement, _ depth: Int = 0) -> String? {
            guard depth < 6 else { return nil }
            var parts: [String] = []
            for child in AX.elements(el, kAXChildrenAttribute).prefix(12) {
                let v = AX.attributes(child, [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute])
                if let t = flat(AX.string(v[0]) , 90) ?? flat(AX.string(v[1]), 90) ?? flat(AX.string(v[2]), 90) { parts.append(t) }
                else if let t = innerText(child, depth + 1) { parts.append(t) }
                if parts.joined().count > 120 { break }
            }
            return flat(parts.joined(separator: " · "), 140)
        }

        /// Where a link goes, without the host when it stays on the same site.
        func address(_ u: URL) -> String {
            guard u.scheme?.hasPrefix("http") == true, var parts = URLComponents(url: u, resolvingAgainstBaseURL: true) else { return "" }
            if let here = snap.site.flatMap({ URL(string: $0.url) }), here.host == u.host, here.port == u.port { parts.scheme = nil; parts.host = nil; parts.port = nil }
            return " → " + String((parts.string ?? u.absoluteString).prefix(180))
        }

        func name0(_ a: String?, _ b: String?) -> String? { (a ?? b).map { String($0.prefix(40)) } }

        func visit(_ el: AXUIElement, depth: Int, parent: String, clip: CGRect, seen: inout [String: Int], inWeb: Bool, inRow: Bool = false, pane: String = "", paneRect: CGRect = .zero) {
            if snap.items.count >= limit || Date() > deadline { snap.truncated = true; return }
            if path.count > 70 { return }
            let v = AX.attributes(el, AX.batchAttributes)
            let role = AX.string(v[0]) ?? "AXUnknown"
            if ignored.contains(role) { return }
            let subrole = AX.string(v[1])
            let size = AX.size(v[9]), origin = AX.point(v[8])
            let frame = origin.flatMap { o in size.map { CGRect(origin: o, size: $0) } }
            var children = (v[10] as? [AXUIElement]) ?? []

            // Skip what's scrolled out of view. The count tells the model there is more.
            if !whole, let f = frame, f.width > 1, f.height > 1, !f.intersects(clip) { snap.hidden += 1; return }

            let title = flat(AX.string(v[2]), 140), desc = flat(AX.string(v[3]), 140)
            let help = flat(AX.string(v[11]), 80), placeholder = flat(AX.string(v[12]), 80)
            var pane = pane, paneRect = paneRect
            if role == "AXWebArea", snap.page == nil {
                snap.page = el
                if let u = (AX.attribute(el, kAXURLAttribute) as? URL) ?? AX.string(AX.attribute(el, kAXURLAttribute)).flatMap(URL.init(string:)),
                   u.scheme?.hasPrefix("http") == true, let host = u.host {
                    let t = title ?? desc ?? snap.title ?? host
                    snap.site = (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host, String(u.absoluteString.prefix(200)), t)
                    pane = "web page"
                    paneRect = frame ?? paneRect
                }
            } else if let f = frame, let place = Self.place(f.intersection(clip), in: area, inside: paneRect), !children.isEmpty {
                pane = (inWeb && snap.site != nil ? "web page, " : "") + place + (name0(title, desc).map { ": \($0)" } ?? "")
                paneRect = f.intersection(clip)
            }
            let isMenu = role == "AXMenuItem" || role == "AXMenuBarItem"
            // Line breaks matter in a document, so they stay visible as ⏎.
            let value = isMenu ? nil : role == "AXTextArea"
                ? AX.string(v[4]).flatMap { t in t.isEmpty ? nil : String(t.prefix(1500)).replacingOccurrences(of: "\n", with: "⏎") + (t.count > 1500 ? "…" : "") }
                : flat(AX.string(v[4]), 220)
            let ident = AX.string(v[5]).flatMap { $0.isEmpty || $0.hasPrefix("_NS:") || $0.count > 40 ? nil : $0 }
            let enabled = AX.bool(v[6]) ?? true, focused = focus.map { CFEqual($0, el) } ?? false, selected = AX.bool(v[13]) ?? false
            let isControl = controls.contains(role) || subrole.map(controls.contains) == true
            let isField = fields.contains(role)

            var name = title ?? desc
            if let t = title, let d = desc, t != d, !t.contains(d) { name = d.contains(t) ? d : "\(t) (\(d))" }
            if name == nil, isControl { name = innerText(el) ?? help ?? ident }
            if name == nil, isField { name = placeholder ?? help ?? ident }

            let base = "\(role):\(ident ?? title ?? desc ?? "")"
            let n = seen[base, default: 0]
            seen[base] = n + 1
            let trail = "\(parent)/\(base)#\(n)"

            var numbered = isControl || isField || (rows.contains(role) && !inRow)
            if !numbered, !inRow || role != "AXCell", maybeClickable.contains(role), name != nil || inWeb, frame.map({ $0.width > 4 && $0.height > 4 }) == true,
               AX.actions(el).contains("AXPress") {
                numbered = true
                name = name ?? innerText(el)
            }

            var line: String?
            if role == "AXStaticText" || role == "AXHeading" {
                line = (value ?? name).map { role == "AXHeading" && !numbered ? "# \($0)" : "\"\($0)\"" }
                if numbered, let t = line { line = "text \(t)" }
            } else if numbered {
                var s = AX.displayRole(role: role, subrole: subrole)
                if let name { s += " \"\(name)\"" }
                if role == "AXCheckBox" || role == "AXRadioButton" || role == "AXSwitch" || subrole == "AXSwitch" || subrole == "AXToggle" {
                    s += value == "1" ? " = on" : value == "0" ? " = off" : ""
                } else if let value, value != name { s += " = \"\(value)\"" }
                if role != "AXRow" || name != nil || selected || children.isEmpty { line = s } else { line = "row" }
            } else if let name, role != "AXWindow" {
                line = role == "AXImage" ? "image \"\(name)\"" : name
            } else if let value, role != "AXWebArea" { line = "\"\(value)\"" }

            // The same name keeps the same number, even when a page rebuilds itself around it.
            var key = trail
            if numbered, let name {
                let k = "\(role)|\(name)", n = names[k, default: 0]
                names[k] = n + 1
                key = "\(k)#\(n)"
            }
            if var s = line {
                if whole, role == "AXLink", let u = AX.attribute(el, kAXURLAttribute) as? URL { s += address(u) }
                var flags: [String] = []
                if !enabled { flags.append("disabled") }
                if focused, isField || numbered { flags.append("focused") }
                if selected { flags.append("selected") }
                if subrole == "AXSecureTextField" { flags.append("password") }
                // Web pages report "collapsed" for everything, so it only counts where something can really open.
                if let open = AX.bool(v[14]) { if open { flags.append("expanded") } else if Self.opens.contains(role) { flags.append("collapsed") } }
                if !flags.isEmpty { s += " [\(flags.joined(separator: ", "))]" }
                snap.items.append(ScreenItem(element: el, key: key, depth: depth, role: role, text: s, frame: frame, numbered: numbered, pane: pane,
                                             classes: inWeb && numbered ? (v[15] as? [String]) ?? [] : []))
            }

            // A named control says it all. Its insides would only repeat the name.
            if isControl, !isMenu, name != nil { return }
            if role == "AXStaticText" { return }
            if isMenu, !selected { return }
            if role == "AXTable" || role == "AXOutline" || role == "AXList",
               let visible = AX.attribute(el, kAXVisibleRowsAttribute) as? [AXUIElement], !visible.isEmpty {
                snap.hidden += max(0, children.count - visible.count - 3)
                children = AX.elements(el, kAXHeaderAttribute) + visible
            }
            let inner = clips.contains(role) ? (frame.map { clip.intersection($0) } ?? clip) : clip
            let isRow = rows.contains(role)
            let mine = snap.items.count - (line == nil ? 0 : 1)
            var ordinals: [String: Int] = [:]
            path.append(el)
            defer { path.removeLast() }
            for child in children where !path.contains(where: { CFEqual($0, child) }) {
                visit(child, depth: line == nil ? depth : depth + 1, parent: trail,
                      clip: inner.isNull ? .zero : inner, seen: &ordinals, inWeb: inWeb || role == "AXWebArea", inRow: inRow || isRow, pane: pane, paneRect: paneRect)
            }
            // A row that only holds text reads better as one line: [3] row "Family".
            if isRow, numbered, line != nil, snap.items.count > mine + 1, !snap.items[(mine + 1)...].contains(where: \.numbered) {
                let inside = snap.items[(mine + 1)...].map { $0.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }.joined(separator: " · ")
                let r = snap.items[mine]
                let flags = r.text.range(of: " [", options: .backwards).map { String(r.text[$0.lowerBound...]) } ?? ""
                snap.items.removeSubrange((mine + 1)...)
                snap.items[mine] = ScreenItem(element: r.element, key: r.key, depth: r.depth, role: r.role,
                                              text: "\(name.map { "row \"\($0)\" " } ?? "row ")\"\(inside.prefix(240))\"\(flags)", frame: r.frame, numbered: true, pane: r.pane, classes: r.classes)
            }
        }

        let everywhere = CGRect(x: -100_000, y: -100_000, width: 200_000, height: 200_000)
        // Open menus sit outside the window and cover it, so they come first.
        var seen: [String: Int] = [:]
        for child in AX.elements(app, kAXChildrenAttribute) where AX.string(AX.attribute(child, kAXRoleAttribute)) == "AXMenu" {
            visit(child, depth: 0, parent: "P", clip: everywhere, seen: &seen, inWeb: false)
        }
        if let window {
            snap.title = AX.string(AX.attribute(window, kAXTitleAttribute))
            snap.frame = AX.frame(window)
            snap.windowID = AX.windowID(window)
            area = snap.frame ?? .zero
            visit(window, depth: 0, parent: "W", clip: snap.frame ?? everywhere, seen: &seen, inWeb: false, paneRect: area)
        }
        locate(&snap, whole: whole)
        if let f = AX.element(app, kAXFocusedUIElementAttribute), let t = AX.string(AX.attribute(f, kAXSelectedTextAttribute)), !t.isEmpty {
            snap.selectedText = String(t.prefix(1500))
        }
        return snap
    }
}
