import AppKit
import SwiftUI

/// The whole app on screen: one capsule that shows what it hears, does and answers.
@MainActor final class PillModel: ObservableObject {
    enum Mode: Equatable { case loading, listening, hearing, thinking, acting, answer, problem }
    @Published var mode: Mode = .loading
    @Published var text = ""
    @Published var level: Float = 0
    var pinned = false
    var stop: () -> Void = {}
}

struct PillView: View {
    @ObservedObject var model: PillModel
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var hover = false

    private var words: String {
        switch model.mode {
        case .loading: model.text.isEmpty ? "Getting ready" : model.text
        case .listening: "Listening"
        default: model.text
        }
    }
    private var quiet: Bool { model.mode == .listening || model.mode == .loading || model.mode == .hearing }

    var body: some View {
        HStack(spacing: 11) {
            Orb(mode: model.mode, level: model.level, still: still).frame(width: 22, height: 22)
            Text(words)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(.white.opacity(quiet ? 0.62 : 1))
                .lineLimit(model.mode == .answer || model.mode == .problem ? 8 : 2)
                .fixedSize(horizontal: false, vertical: true)
                .id(words)
                .transition(still ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 7)), removal: .opacity.combined(with: .offset(y: -7))))
            if hover {
                Button(action: model.stop) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.75))
                        .frame(width: 22, height: 22).background(.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain).transition(.opacity.combined(with: .scale(scale: 0.8)))
                .accessibilityLabel("Stop")
            }
        }
        .padding(.leading, 13).padding(.trailing, hover ? 11 : 18).padding(.vertical, 12)
        .background(Color(white: 0.07).opacity(0.94), in: RoundedRectangle(cornerRadius: 23, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 23, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.28), radius: 18, y: 8)
        .frame(maxWidth: 520)
        .onHover { hover = $0; model.pinned = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 26)
        .animation(still ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.84), value: words)
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: hover)
        .accessibilityElement(children: .combine)
    }
}

/// Swells with the voice, turns while thinking, holds still while waiting.
private struct Orb: View {
    let mode: PillModel.Mode
    let level: Float
    let still: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still || mode == .answer || mode == .problem)) { t in
            let now = t.date.timeIntervalSinceReferenceDate
            let busy = mode == .thinking || mode == .acting || mode == .loading
            ZStack {
                Circle().fill(.white.opacity(0.14)).scaleEffect(mode == .listening || mode == .hearing ? 0.8 + CGFloat(level) * 0.75 : 0.9)
                if busy {
                    Circle().trim(from: 0, to: 0.32).stroke(.white, style: .init(lineWidth: 2.4, lineCap: .round))
                        .padding(3).rotationEffect(.radians(now * 5.2))
                } else if mode == .problem {
                    Image(systemName: "exclamationmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                } else if mode == .answer {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                } else {
                    Circle().fill(.white).frame(width: 9, height: 9).scaleEffect(1 + CGFloat(level) * 0.55)
                }
            }
            .animation(.easeOut(duration: 0.09), value: level)
        }
    }
}

@MainActor final class PillPanel {
    let model = PillModel()
    private let panel: NSPanel
    private var hide: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 580, height: 260), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.sharingType = .none
        panel.contentView = PassThrough(rootView: PillView(model: model))
    }

    func show() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let f = screen?.visibleFrame { panel.setFrameOrigin(.init(x: f.midX - 290, y: f.minY)) }
        guard !panel.isVisible || panel.alphaValue < 1 else { return }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
    }

    func close() {
        hide?.cancel()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 }) { [panel] in
            MainActor.assumeIsolated { if panel.alphaValue < 0.01 { panel.orderOut(nil) } }
        }
    }

    func set(_ mode: PillModel.Mode, _ text: String = "", then: (() -> Void)? = nil, after: TimeInterval = 0) {
        hide?.cancel()
        model.mode = mode
        model.text = text
        if let then { wait(after, then) }
    }

    /// Text you're pointing at stays until you're done with it.
    private func wait(_ time: TimeInterval, _ then: @escaping () -> Void) {
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.model.pinned { self.wait(1.5, then) } else { then() }
            }
        }
        hide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + time, execute: w)
    }

    /// Clicks beside the capsule go to whatever is underneath.
    private final class PassThrough: NSHostingView<PillView> {
        override func hitTest(_ p: NSPoint) -> NSView? {
            guard let hit = super.hitTest(p) else { return nil }
            return p.y < 26 || p.y > 26 + 180 || abs(p.x - bounds.midX) > 260 ? nil : hit
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}
