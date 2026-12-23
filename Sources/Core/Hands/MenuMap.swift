import ApplicationServices

/// An app's menu bar is a ready-made map of what it can do. This reads it without opening anything.
enum MenuMap {
    static func shortcut(char: String?, modifiers: Int?) -> String? {
        guard let c = char, c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value, let m = modifiers, m < 16 else { return nil }
        let special: [UInt32: String] = [0xF700: "up", 0xF701: "down", 0xF702: "left", 0xF703: "right", 8: "backspace", 127: "backspace", 13: "return", 9: "tab", 27: "escape", 32: "space"]
        guard let key = special[v] ?? (v > 32 && !(0xE000...0xF8FF).contains(v) ? c.lowercased() : nil) else { return nil }
        var parts: [String] = []
        if m & 8 == 0 { parts.append("cmd") }
        if m & 4 != 0 { parts.append("ctrl") }
        if m & 2 != 0 { parts.append("alt") }
        if m & 1 != 0 { parts.append("shift") }
        return (parts + [key]).joined(separator: "+")
    }

    /// Commands with their shortcuts. Entries without one are only counted, because lists such as history,
    /// bookmarks and open windows can be private. The menu step shows them when they're needed.
    static func read(_ app: AXUIElement) -> String? {
        guard let bar = AX.element(app, kAXMenuBarAttribute) else { return nil }
        var lines: [String] = []
        for top in AX.elements(bar, kAXChildrenAttribute).dropFirst() {
            guard let name = AX.string(AX.attribute(top, kAXTitleAttribute)), !name.isEmpty, let menu = AX.elements(top, kAXChildrenAttribute).first else { continue }
            var known: [String] = [], other = 0
            for item in AX.elements(menu, kAXChildrenAttribute) {
                let v = AX.attributes(item, [kAXTitleAttribute, "AXMenuItemCmdChar", "AXMenuItemCmdModifiers"])
                guard let title = AX.string(v[0]), !title.isEmpty else { continue }
                if let keys = shortcut(char: AX.string(v[1]), modifiers: (v[2] as? NSNumber)?.intValue) { known.append("\(title.prefix(40)) (\(keys))") } else { other += 1 }
            }
            guard !known.isEmpty || other > 0 else { continue }
            lines.append("\(name): " + (known.prefix(22) + (other > 0 ? ["\(other) more without a shortcut"] : [])).joined(separator: ", "))
        }
        return lines.isEmpty ? nil : String(lines.joined(separator: "\n").prefix(3500))
    }
}
