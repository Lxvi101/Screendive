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
    var id = 0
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

    var signature: Int {
        var h = Hasher()
        h.combine(title)
        for i in items { h.combine(i.key); h.combine(i.text) }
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
    static var maxItems = 700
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

    static func read(app: AXUIElement, window: AXUIElement?) -> ScreenSnapshot {
        var snap = ScreenSnapshot()
        let deadline = Date().addingTimeInterval(budget)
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

        func visit(_ el: AXUIElement, depth: Int, parent: String, clip: CGRect, seen: inout [String: Int], inWeb: Bool, inRow: Bool = false) {
            if snap.items.count >= maxItems || Date() > deadline { snap.truncated = true; return }
            if path.count > 70 { return }
            let v = AX.attributes(el, AX.batchAttributes)
            let role = AX.string(v[0]) ?? "AXUnknown"
            if ignored.contains(role) { return }
            let subrole = AX.string(v[1])
            let size = AX.size(v[9]), origin = AX.point(v[8])
            let frame = origin.flatMap { o in size.map { CGRect(origin: o, size: $0) } }
            var children = (v[10] as? [AXUIElement]) ?? []

            // Skip what's scrolled out of view. The count tells the model there is more.
            if let f = frame, f.width > 1, f.height > 1, !f.intersects(clip) { snap.hidden += 1; return }

            let title = flat(AX.string(v[2]), 140), desc = flat(AX.string(v[3]), 140)
            let help = flat(AX.string(v[11]), 80), placeholder = flat(AX.string(v[12]), 80)
            if role == "AXWebArea", snap.page == nil { snap.page = el }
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
            let key = "\(parent)/\(base)#\(n)"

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

            if var s = line {
                var flags: [String] = []
                if !enabled { flags.append("disabled") }
                if focused, isField || numbered { flags.append("focused") }
                if selected { flags.append("selected") }
                if subrole == "AXSecureTextField" { flags.append("password") }
                if let open = AX.bool(v[14]) { flags.append(open ? "expanded" : "collapsed") }
                if !flags.isEmpty { s += " [\(flags.joined(separator: ", "))]" }
                snap.items.append(ScreenItem(element: el, key: key, depth: depth, role: role, text: s, frame: frame, numbered: numbered))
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
                visit(child, depth: line == nil ? depth : depth + 1, parent: key,
                      clip: inner.isNull ? .zero : inner, seen: &ordinals, inWeb: inWeb || role == "AXWebArea", inRow: inRow || isRow)
            }
            // A row that only holds text reads better as one line: [3] row "Family".
            if isRow, numbered, line != nil, snap.items.count > mine + 1, !snap.items[(mine + 1)...].contains(where: \.numbered) {
                let inside = snap.items[(mine + 1)...].map { $0.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }.joined(separator: " · ")
                let r = snap.items[mine]
                let flags = r.text.range(of: " [", options: .backwards).map { String(r.text[$0.lowerBound...]) } ?? ""
                snap.items.removeSubrange((mine + 1)...)
                snap.items[mine] = ScreenItem(element: r.element, key: r.key, depth: r.depth, role: r.role,
                                              text: "\(name.map { "row \"\($0)\" " } ?? "row ")\"\(inside.prefix(240))\"\(flags)", frame: r.frame, numbered: true)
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
            visit(window, depth: 0, parent: "W", clip: snap.frame ?? everywhere, seen: &seen, inWeb: false)
        }
        if let f = AX.element(app, kAXFocusedUIElementAttribute), let t = AX.string(AX.attribute(f, kAXSelectedTextAttribute)), !t.isEmpty {
            snap.selectedText = String(t.prefix(1500))
        }
        return snap
    }
}
