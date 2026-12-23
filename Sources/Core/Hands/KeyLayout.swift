import AppKit
import Carbon.HIToolbox

/// Which key types which character on the keyboard layout in use. On a German layout Z, Y, + and - sit elsewhere than on
/// a US one, so fixed key positions would send the wrong shortcut.
final class KeyLayout: @unchecked Sendable {
    static let shared = KeyLayout()
    private var keys: [Character: (code: CGKeyCode, shift: Bool, option: Bool)] = [:]
    private let lock = NSLock()

    private init() {
        // The input source functions only work on the main thread.
        if Thread.isMainThread { refresh() } else { DispatchQueue.main.sync { refresh() } }
        DistributedNotificationCenter.default().addObserver(forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    private func refresh() {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let found = Self.map(data)
        lock.withLock { keys = found }
    }

    static func map(_ layout: Data) -> [Character: (code: CGKeyCode, shift: Bool, option: Bool)] {
        var out: [Character: (code: CGKeyCode, shift: Bool, option: Bool)] = [:]
        layout.withUnsafeBytes { p in
            guard let table = p.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            // Plain keys first, so the simplest way to type a character wins. The keypad (65 and up) comes last.
            for (shift, option) in [(false, false), (true, false), (false, true), (true, true)] {
                for code in Array(0..<65) + Array(65..<96) {
                    var dead: UInt32 = 0, count = 0, chars = [UniChar](repeating: 0, count: 4)
                    let mods = UInt32((shift ? shiftKey : 0) | (option ? optionKey : 0)) >> 8
                    guard UCKeyTranslate(table, UInt16(code), UInt16(kUCKeyActionDown), mods, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &count, &chars) == noErr, count == 1,
                          let c = String(utf16CodeUnits: chars, count: 1).first, !c.isWhitespace, c.asciiValue.map({ $0 > 31 }) != false else { continue }
                    if out[c] == nil { out[c] = (CGKeyCode(code), shift, option) }
                }
            }
        }
        return out
    }

    func key(_ c: Character) -> (code: CGKeyCode, shift: Bool, option: Bool)? { lock.withLock { keys[c] } }
}
