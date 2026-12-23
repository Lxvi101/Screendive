import AppKit
import SwiftUI

/// Draws the interface to image files, so it can be checked without a session.
@MainActor enum Preview {
    static func write(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let states: [(PillModel.Mode, String)] = [(.listening, ""), (.thinking, "Open the calendar and go to next Friday"), (.acting, "Clicked button \"Add\"."),
                                                  (.answer, "Seven plus five is 12."), (.answer, "You have three meetings on Friday. The first one is at nine with Ana, then lunch at twelve thirty and a call with John at four."), (.problem, "I got stuck and stopped.")]
        let all = VStack(spacing: 0) {
            ForEach(0..<states.count, id: \.self) { i in
                let m = PillModel()
                let _ = { m.mode = states[i].0; m.text = states[i].1; m.level = 0.5 }()
                PillView(model: m).frame(width: 580, height: 118)
            }
        }.background(LinearGradient(colors: [.init(white: 0.93), .init(white: 0.8)], startPoint: .top, endPoint: .bottom))
        save(all, folder.appendingPathComponent("pill.png"))
        let g = GuideState()
        g.here = true
        save(GuideCard(state: g, close: {}).background(Color(white: 0.85)), folder.appendingPathComponent("guide.png"))
        // A press in the middle of the card must start the drag, the close button must stay clickable.
        let real = PermissionGuide(.screen) { _, _ in }
        if let c = real.content {
            c.layoutSubtreeIfNeeded()
            let m = PermissionGuide.margin, h = PermissionGuide.card.height
            print("icon drags:", c.hitTest(.init(x: m + 40, y: m + h / 2)) is PermissionGuide.DragSource, "· text drags:", c.hitTest(.init(x: m + 180, y: m + h / 2)) is PermissionGuide.DragSource,
                  "· close clicks:", !(c.hitTest(.init(x: m + 306, y: m + h / 2)) is PermissionGuide.DragSource))
        }
        let board = NSPasteboard(name: .init("screendive.preview"))
        board.clearContents()
        board.writeObjects([PermissionGuide.DragSource.payload])
        let carried = (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
        print("carries:", carried?.path ?? "nothing", "· is this app:", carried?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL)
        let big = NSRect(x: 0, y: 0, width: 1800, height: 1100)
        for (n, r) in [("middle", NSRect(x: 500, y: 300, width: 720, height: 620)), ("tall, left", NSRect(x: 20, y: 0, width: 720, height: 1080)), ("tall, right", NSRect(x: 1070, y: 0, width: 720, height: 1080))] {
            let (p, side) = PermissionGuide.spot(settings: r, visible: big)
            let card = NSRect(origin: .init(x: p.x + PermissionGuide.margin, y: p.y + PermissionGuide.margin), size: PermissionGuide.card)
            print("settings \(n): card \(side), on screen \(big.contains(card)), clear of the window \(!card.intersects(r))")
        }
        for ready in [false, true] {
            let n = Needs()
            n.control = true; n.key = ready; n.microphone = ready; n.voice = ready; n.pictures = ready
            save(SetupView(needs: n, live: false) {}.background(Color(nsColor: .windowBackgroundColor)), folder.appendingPathComponent(ready ? "setup-ready.png" : "setup.png"))
        }
    }
    /// The session player, with the sessions in the folder it is pointed to.
    static func sessions(to url: URL, dark: Bool, _ script: String) async {
        let s = SessionsWindow(), w = NSWindow(contentRect: .init(x: -4000, y: 0, width: 1240, height: 760), styleMask: .borderless, backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = s.make()
        w.backgroundColor = .windowBackgroundColor
        w.orderFrontRegardless()
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        if !script.isEmpty { print((try? await s.web.evaluateJavaScript(script)) ?? "nil") }
        try? await Task.sleep(nanoseconds: 900_000_000)
        if let i = try? await s.web.takeSnapshot(configuration: nil), let t = i.tiffRepresentation, let r = NSBitmapImageRep(data: t) { try? r.representation(using: .png, properties: [:])?.write(to: url) }
    }
    private static func save(_ v: some View, _ url: URL) {
        let h = NSHostingView(rootView: v)
        h.frame = NSRect(origin: .zero, size: h.fittingSize)
        let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.contentView = h
        h.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        guard let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return }
        h.cacheDisplay(in: h.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
