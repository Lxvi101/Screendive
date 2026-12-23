import AppKit
import Carbon.HIToolbox
import Core
import SwiftUI

@MainActor final class AppController: NSObject, NSApplicationDelegate {
    private let pill = PillPanel()
    private let needs = Needs()
    private let hands = Computer()
    private let log = Log()
    private var agent: Agent!
    private var recognizer: Recognizer?
    private var listener: Listener?
    private var on = false
    private var talking = false
    private var item: NSStatusItem!
    private var setup: NSWindow?
    private var hotkey: EventHotKeyRef?
    private var guide: PermissionGuide?

    func applicationDidFinishLaunching(_ n: Notification) {
        agent = Agent(hands: hands, config: .load(), log: log) { [weak self] e in Task { @MainActor in self?.show(e) } }
        pill.model.stop = { [weak self] in self?.stop() }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Screendive")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        registerHotkey()
        needs.refresh()
        log.write("launch", ["version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev", "microphone": needs.microphone, "accessibility": needs.control, "screenRecording": needs.pictures, "voice": needs.voice, "key": needs.key])
        if needs.ready { Task { await prepare() } }
        if !needs.ready || !needs.pictures || !UserDefaults.standard.bool(forKey: "started") { openSetup() }
    }

    // MARK: Session

    /// Loads the speech model ahead of time so the first sentence isn't slow.
    private func prepare() async {
        guard listener == nil, Recognizer.isDownloaded else { return }
        do {
            let r: Recognizer
            if let recognizer { r = recognizer } else { r = try await Recognizer(); recognizer = r }
            listener = try await Listener(recognizer: r) { [weak self] e in Task { @MainActor in self?.hear(e) } }
            listener?.language = UserDefaults.standard.string(forKey: "language")
        } catch {
            log.write("error", ["text": "speech model: \(error)"])
            pill.show()
            pill.set(.problem, "The voice model couldn't load. \(error.localizedDescription)", then: { [weak self] in self?.pill.close() }, after: 6)
        }
    }

    @objc func toggle() { on ? stop() : start() }

    func start() {
        needs.refresh()
        guard needs.ready else { return openSetup() }
        setup?.close()
        UserDefaults.standard.set(true, forKey: "started")
        on = true
        pill.show()
        if listener == nil { pill.set(.loading) }
        Task {
            await agent.update(.load())
            await agent.warm()
            await prepare()
            guard on, let listener else { return }
            do { try listener.start(); pill.set(.listening); log.write("listening") }
            catch { on = false; pill.set(.problem, error.localizedDescription, then: { [weak self] in self?.pill.close() }, after: 5) }
        }
    }

    @objc func stop() {
        on = false
        talking = false
        answer = nil
        listener?.stop()
        Task { await agent.stop(); await agent.forget() }
        pill.close()
        log.write("stopped")
    }

    private func hear(_ e: ListenEvent) {
        guard on else { return }
        switch e {
        case .level(let v): pill.model.level = v
        case .speaking:
            talking = true
            Task { await agent.ready() }
            // Work in progress stays on screen. Talking alone changes nothing.
            // An answer stays up too, until there is a real new request.
            if !working, !answering { pill.set(.hearing, "…") }
        case .pausing: Task { await agent.readAhead() }
        case .maybe(let text):
            if !working, !answering { pill.set(.hearing, text) }
            Task { await agent.prepare(text) }
        case .heard(let text, let ms):
            talking = false
            log.write("transcribed", ["text": text, "ms": ms])
            if !working { pill.set(.thinking, text) }
            Task { await agent.hear(text) }
        case .nothing:
            talking = false
            if !working, !answering { pill.set(.listening) }
        case .failed(let t): pill.set(.problem, t, then: { [weak self] in self?.idle() }, after: 5)
        }
    }

    /// Time to notice an answer, read it calmly and look away and back.
    private func reading(_ t: String) -> TimeInterval { max(12, 6 + Double(t.count) / 9) }
    private var answer: (text: String, until: Date)?
    private var answering: Bool { pill.model.mode == .answer || pill.model.mode == .problem }

    private func present(_ t: String, until end: Date? = nil) {
        let end = end ?? Date().addingTimeInterval(reading(t))
        answer = (t, end)
        pill.set(.answer, t, then: { [weak self] in self?.answer = nil; self?.idle() }, after: max(2, end.timeIntervalSinceNow))
    }

    private var working: Bool { pill.model.mode == .thinking || pill.model.mode == .acting }
    private func idle() { if on, !talking { pill.set(.listening) } }

    private func show(_ e: AgentEvent) {
        guard on else { return }
        switch e {
        case .thinking: if pill.model.mode != .acting { pill.model.mode = .thinking }
        case .step(let t):
            // Control numbers are for the model, not for people.
            pill.set(.acting, t.replacingOccurrences(of: #"\[\d+\] [^"]*"([^"]*)".*$"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"\[\d+\] "#, with: "", options: .regularExpression))
        case .reply(let t):
            if t.contains("(ignored)") {
                // It wasn't meant for us, so bring back the answer that was being read.
                if let a = answer, a.until > Date() { return present(a.text, until: a.until) }
                return idle()
            }
            present(t)
        case .failed(let t): pill.set(.problem, t, then: { [weak self] in self?.idle() }, after: reading(t))
        }
    }

    // MARK: Setup

    @objc func openSetup() {
        needs.refresh()
        if setup == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SetupView(needs: needs, grant: { [weak self] in self?.ask($0) }) { [weak self] in
                guard let self else { return }
                if self.needs.ready { self.start() } else { NSSound.beep() }
            }))
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            // Stays above System Settings so the icon can be dragged across.
            w.level = .floating
            w.center()
            setup = w
        }
        NSApp.activate(ignoringOtherApps: true)
        setup?.makeKeyAndOrderFront(nil)
    }

    /// Setup steps aside while the app is dragged into System Settings, then comes back.
    private func ask(_ grant: Grant) {
        guide?.end(false, false)
        setup?.orderOut(nil)
        let g = PermissionGuide(grant) { [weak self] granted, restart in
            guard let self else { return }
            self.guide = nil
            self.log.write("permission", ["name": grant.rawValue, "granted": granted, "restart": restart])
            if restart { self.relaunch() } else { self.openSetup() }
        }
        guide = g
        g.start()
    }

    private func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.1; done; open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: Shortcut

    private func registerHotkey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            let c = Unmanaged<AppController>.fromOpaque(me!).takeUnretainedValue()
            MainActor.assumeIsolated { c.toggle() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x53434456, id: 1), GetApplicationEventTarget(), 0, &hotkey)
    }
}

extension AppController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let t = menu.addItem(withTitle: on ? "Stop" : "Start", action: #selector(toggle), keyEquivalent: " ")
        t.keyEquivalentModifierMask = [.control, .option]
        t.target = self
        menu.addItem(.separator())
        let lang = NSMenu()
        for (name, code) in [("Automatic", nil), ("English", "en"), ("Deutsch", "de")] as [(String, String?)] {
            let i = lang.addItem(withTitle: name, action: #selector(pickLanguage(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = code
            i.state = UserDefaults.standard.string(forKey: "language") == code ? .on : .off
        }
        menu.addItem(withTitle: "Language", action: nil, keyEquivalent: "").submenu = lang
        menu.addItem(withTitle: "Setup", action: #selector(openSetup), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Log", action: #selector(openLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Screendive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }
    @objc func pickLanguage(_ i: NSMenuItem) {
        UserDefaults.standard.set(i.representedObject as? String, forKey: "language")
        listener?.language = i.representedObject as? String
    }
    @objc func openLog() { NSWorkspace.shared.activateFileViewerSelecting([Log.file]) }
}
