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
    private var said = ""
    /// What a longer task is busy with, and until when something it said stays readable.
    private var status: String?
    private var held = Date.distantPast
    private var item: NSStatusItem!
    private var setup: NSWindow?
    private var hotkey: EventHotKeyRef?
    private var guide: PermissionGuide?
    private var recorder: Recorder?
    private lazy var sessions = SessionsWindow()
    static var records: Bool { get { UserDefaults.standard.bool(forKey: "record") } set { UserDefaults.standard.set(newValue, forKey: "record") } }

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
            let l = try await Listener(recognizer: r) { [weak self] e in Task { @MainActor in self?.hear(e) } }
            l.language = UserDefaults.standard.string(forKey: "language")
            l.finished = { [agent] in await agent!.finished($0) }
            l.takeBack = { [weak self, agent] in
                guard await agent!.takeBack() else { return false }
                Task { @MainActor in self?.resume() }
                return true
            }
            l.note = { [log] in log.write($0, $1) }
            l.tape = { [log] in log.recorder?.hear($0) }
            listener = l
            if !TurnModel.isDownloaded { try? await TurnModel.download() }
            do { l.turn = try TurnModel() } catch { log.write("error", ["text": "turn model: \(error.localizedDescription)"]) }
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
            record()
            do { try listener.start(); pill.set(.listening); log.write("listening") }
            catch { on = false; pill.set(.problem, error.localizedDescription, then: { [weak self] in self?.pill.close() }, after: 5) }
        }
    }

    @objc func stop() {
        on = false
        talking = false
        answer = nil
        status = nil
        listener?.stop()
        pill.close()
        log.write("stopped")
        let r = recorder
        recorder = nil
        Task {
            await agent.stop()
            await agent.forget()
            // The last steps still belong to the recording.
            for _ in 0..<60 where await agent.busy { try? await Task.sleep(nanoseconds: 50_000_000) }
            if let r { if log.recorder === r { log.recorder = nil }; await r.finish() }
        }
    }

    private func record() {
        guard Self.records, recorder == nil else { return }
        do {
            let r = try Recorder()
            recorder = r
            log.recorder = r
            r.write("session", ["version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"])
            if needs.pictures { Task { await r.startFilm() } }
        } catch { log.write("error", ["text": "recording: \(error.localizedDescription)"]) }
    }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let r = recorder else { return .terminateNow }
        recorder = nil
        log.recorder = nil
        Task { await r.finish(); app.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// The sentence wasn't over after all. Back to listening, with what was said so far still on screen.
    private func resume() {
        talking = true
        if on { pill.set(.hearing, said.isEmpty ? "…" : said + " …") }
    }

    private func hear(_ e: ListenEvent) {
        guard on else { return }
        switch e {
        case .level(let v): pill.model.level = v
        case .speaking:
            talking = true
            log.write("speaking")
            Task { await agent.ready() }
            // Work in progress stays on screen. Talking alone changes nothing.
            // An answer stays up too, until there is a real new request.
            if !working, !answering, pill.model.mode != .hearing { pill.set(.hearing, "…") }
        case .pausing: Task { await agent.readAhead() }
        case .maybe(let text):
            said = text
            if !working, !answering { pill.set(.hearing, text) }
            Task { await agent.prepare(text) }
        case .heard(let text, let ms):
            talking = false
            log.write("transcribed", ["text": text, "ms": ms])
            if !working { pill.set(.thinking, text) }
            Task { await agent.hear(text) }
        case .nothing:
            talking = false
            Task { await agent.goOn() }
            if !working, !answering { pill.set(.listening) }
        case .failed(let t): pill.set(.problem, t, then: { [weak self] in self?.idle() }, after: 5)
        }
    }

    /// Time to notice an answer, read it calmly and look away and back.
    private func reading(_ t: String) -> TimeInterval { max(12, 6 + Double(t.count) / 9) }
    private var answer: (text: String, until: Date)?
    private var answering: Bool { pill.model.mode == .answer || pill.model.mode == .problem }

    private func present(_ raw: String, until end: Date? = nil) {
        let t = raw.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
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
        case .status(let t):
            status = t
            if held < Date() { pill.set(.acting, t) }
        case .say(let t):
            held = Date().addingTimeInterval(max(5, Double(t.count) / 12))
            pill.set(.acting, t, then: { [weak self] in if let self, self.working { self.pill.set(.acting, self.status ?? "…") } }, after: held.timeIntervalSinceNow)
        case .step(let t):
            // On a longer task, what it's trying to do says more than each click.
            if status != nil || held > Date() { return }
            // Control numbers are for the model, not for people.
            pill.set(.acting, t.replacingOccurrences(of: #"\[\d+\] [^"]*"([^"]*)".*$"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"\[\d+\] "#, with: "", options: .regularExpression))
        case .reply(let t):
            status = nil
            // The sentence broke off. Wait for the rest without saying anything.
            if t.contains("(more)") { return idle() }
            if t.contains("(ignored)") {
                // It wasn't meant for us, so bring back the answer that was being read.
                if let a = answer, a.until > Date() { return present(a.text, until: a.until) }
                return idle()
            }
            present(t)
        case .failed(let t):
            status = nil
            pill.set(.problem, t, then: { [weak self] in self?.idle() }, after: reading(t))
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
        menu.addItem(withTitle: "Sessions", action: #selector(openSessions), keyEquivalent: "").target = self
        let rec = menu.addItem(withTitle: "Record Sessions", action: #selector(toggleRecording), keyEquivalent: "")
        rec.target = self
        rec.state = Self.records ? .on : .off
        menu.addItem(withTitle: "Notes", action: #selector(openNotes), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Log", action: #selector(openLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Screendive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }
    @objc func pickLanguage(_ i: NSMenuItem) {
        UserDefaults.standard.set(i.representedObject as? String, forKey: "language")
        listener?.language = i.representedObject as? String
    }
    @objc func openSessions() { sessions.show() }
    /// Off until the user wants it, because a recording shows everything on screen.
    @objc func toggleRecording() {
        Self.records.toggle()
        if on, Self.records { record() } else if !Self.records, let r = recorder { recorder = nil; log.recorder = nil; Task { await r.finish() } }
    }
    /// What it has learned, one readable file per app and site.
    @objc func openNotes() {
        try? FileManager.default.createDirectory(at: Notes.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Notes.folder)
    }
    @objc func openLog() { NSWorkspace.shared.activateFileViewerSelecting([Log.file]) }
}
