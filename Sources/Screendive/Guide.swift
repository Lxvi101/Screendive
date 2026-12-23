import AppKit
import SwiftUI

/// A permission you grant by dropping the app into a list in System Settings.
enum Grant: String {
    case control = "Accessibility", screen = "ScreenCapture"
    var allowed: Bool { self == .control ? AXIsProcessTrusted() : CGPreflightScreenCaptureAccess() }
    var pane: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(rawValue)")! }

    /// macOS tells a running app about Screen Recording only after a restart. A fresh helper process sees it right away.
    func allowedForNewProcess() async -> Bool {
        if allowed { return true }
        guard self == .screen, let exe = Bundle.main.executableURL else { return false }
        return await withCheckedContinuation { c in
            let p = Process()
            p.executableURL = exe
            p.arguments = ["permission", rawValue]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { c.resume(returning: $0.terminationStatus == 0) }
            do { try p.run() } catch { c.resume(returning: false) }
        }
    }
}

@MainActor final class GuideState: ObservableObject {
    enum Side { case below, beside }
    @Published var side: Side = .below
    @Published var here = false
    @Published var dragging = false
    @Published var dropped = false
    @Published var done = false
}

/// The card that docks to System Settings, follows its window and carries the app into the list.
@MainActor final class PermissionGuide {
    static let card = CGSize(width: 330, height: 84), margin: CGFloat = 26
    private let grant: Grant
    private let state = GuideState()
    private let panel: NSPanel
    private var timer: Timer?
    private var tick = 0
    private var checking = false
    private var missing = 0
    private let finish: (_ granted: Bool, _ needsRestart: Bool) -> Void

    init(_ grant: Grant, finish: @escaping (Bool, Bool) -> Void) {
        self.grant = grant
        self.finish = finish
        let size = CGSize(width: Self.card.width + 2 * Self.margin, height: Self.card.height + 2 * Self.margin)
        panel = NSPanel(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        let host = FirstClick(rootView: GuideCard(state: state, close: { [weak self] in self?.end(false, false) }))
        host.frame = .init(origin: .zero, size: size)
        panel.contentView = host
        let drag = DragSource(frame: .init(x: Self.margin, y: Self.margin, width: Self.card.width - 44, height: Self.card.height))
        drag.onDrag = { [weak self] on in withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { self?.state.dragging = on } }
        // macOS can add the app but leave its switch off.
        drag.onDrop = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { self?.state.dropped = true } }
        }
        host.addSubview(drag)
    }
    var content: NSView? { panel.contentView }

    func start() {
        NSWorkspace.shared.open(grant.pane)
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.step() } }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func end(_ granted: Bool, _ restart: Bool) {
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        withAnimation(.easeIn(duration: 0.18)) { state.here = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [panel, finish] in panel.orderOut(nil); finish(granted, restart) }
    }

    private func step() {
        tick += 1
        if let settings = Self.settingsWindow() {
            missing = 0
            place(beside: settings)
        } else {
            missing += 1
            // Settings was closed. Its window can take a few seconds to appear the first time.
            if missing > (state.here ? 45 : 240), !state.done { return end(false, false) }
        }
        guard tick % 20 == 0, !checking, !state.done else { return }
        checking = true
        Task {
            let ok = await grant.allowedForNewProcess()
            checking = false
            guard ok, !state.done, timer != nil else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.65)) { state.done = true }
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            let restart = !grant.allowed
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.end(true, restart) }
        }
    }

    /// The System Settings window in AppKit coordinates.
    static func settingsWindow() -> NSRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let frames = all.compactMap { w -> CGRect? in
            guard w[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier, w[kCGWindowLayer as String] as? Int == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 400, r.height > 300 else { return nil }
            return r
        }
        guard let r = frames.first, let top = NSScreen.screens.first?.frame.height else { return nil }
        return NSRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
    }

    /// Under the list if there's room, otherwise next to the window.
    static func spot(settings s: NSRect, visible v: NSRect) -> (NSPoint, GuideState.Side) {
        let side = min(220, s.width * 0.3)
        let mid = s.minX + side + (s.width - side) / 2
        let x = min(max(mid - card.width / 2, v.minX + 8), v.maxX - card.width - 8)
        var p: NSPoint, where_: GuideState.Side = .below
        if s.minY - 12 - card.height >= v.minY { p = .init(x: x, y: s.minY - 12 - card.height) }
        else if s.maxX + 12 + card.width <= v.maxX { p = .init(x: s.maxX + 12, y: s.midY); where_ = .beside }
        else if s.minX - 12 - card.width >= v.minX { p = .init(x: s.minX - 12 - card.width, y: s.midY); where_ = .beside }
        else { p = .init(x: x, y: max(v.minY + 8, s.minY + 12)) }
        return (.init(x: p.x - margin, y: p.y - margin), where_)
    }

    private func place(beside s: NSRect) {
        let v = NSScreen.screens.first { $0.frame.intersects(s) }?.visibleFrame ?? s
        let (p, side) = Self.spot(settings: s, visible: v)
        if state.side != side { state.side = side }
        if panel.frame.origin != p { panel.setFrameOrigin(p) }
        if !panel.isVisible { panel.orderFrontRegardless() }
        if !state.here { withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { state.here = true } }
    }

    private final class FirstClick: NSHostingView<GuideCard> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// Hands the real app bundle to System Settings.
    final class DragSource: NSView, NSDraggingSource {
        var onDrag: (Bool) -> Void = { _ in }
        var onDrop: () -> Void = {}
        static var payload: NSURL { Bundle.main.bundleURL as NSURL }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDragged(with event: NSEvent) {
            let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath), at = convert(event.locationInWindow, from: nil)
            let item = NSDraggingItem(pasteboardWriter: Self.payload)
            item.setDraggingFrame(.init(x: at.x - 32, y: at.y - 32, width: 64, height: 64), contents: icon)
            onDrag(true)
            beginDraggingSession(with: [item], event: event, source: self)
        }
        func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { [.copy, .generic] }
        func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { onDrag(false); if !operation.isEmpty { onDrop() } }
    }
}

struct GuideCard: View {
    @ObservedObject var state: GuideState
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var nudge = false

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)).resizable().frame(width: 54, height: 54)
                .opacity(state.dragging ? 0.25 : 1)
                .offset(x: state.side == .beside && nudge ? -5 : 0, y: state.side == .below && nudge ? -5 : 0)
            Text(state.done ? "Allowed" : state.dropped ? "Switch it on" : "Drag into the list").font(.system(size: 16, weight: .semibold))
                .contentTransition(.opacity)
            Spacer(minLength: 0)
            Image(systemName: state.done ? "checkmark" : state.side == .below ? "arrow.up" : "arrow.left")
                .font(.system(size: 16, weight: .bold)).foregroundStyle(.secondary)
                .offset(y: state.side == .below && nudge && !state.done ? -4 : 0)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel("Close")
        }
        .padding(.leading, 15).padding(.trailing, 12)
        .frame(width: PermissionGuide.card.width, height: PermissionGuide.card.height)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .padding(PermissionGuide.margin)
        .scaleEffect(state.here ? 1 : 0.92, anchor: .top).opacity(state.here ? 1 : 0).offset(y: state.here ? 0 : 18)
        .onAppear { if !still { withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) { nudge = true } } }
    }
}
