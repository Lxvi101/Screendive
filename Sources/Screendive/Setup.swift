import AppKit
import AVFoundation
import Core
import SwiftUI

/// Everything Screendive needs, read live from macOS.
@MainActor final class Needs: ObservableObject {
    @Published var microphone = false
    @Published var control = false
    @Published var pictures = false
    @Published var key = false
    @Published var voice = false
    @Published var download: Double?
    @Published var problem: String?
    var ready: Bool { microphone && control && key && voice }

    func refresh() {
        let m = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let c = AXIsProcessTrusted(), p = CGPreflightScreenCaptureAccess(), k = !ModelConfig.load().key.isEmpty, v = Recognizer.isDownloaded
        if m != microphone { microphone = m }
        if c != control { control = c }
        if p != pictures { pictures = p }
        if k != key { key = k }
        if v != voice { voice = v }
    }

    func open(_ pane: String) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")!) }

    func fetchVoice() {
        guard download == nil else { return }
        download = 0
        problem = nil
        Task {
            do { try await Recognizer.download { p in Task { @MainActor in self.download = p } } }
            catch { problem = error.localizedDescription }
            download = nil
            refresh()
        }
    }
}

struct SetupView: View {
    @ObservedObject var needs: Needs
    var live = true
    @State private var key = ""
    var grant: (Grant) -> Void = { _ in }
    let start: () -> Void
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)).resizable().frame(width: 64, height: 64)
                Text("Screendive").font(.system(size: 28, weight: .bold)).tracking(-0.6)
            }
            .padding(.bottom, 22)
            row("mic.fill", "Microphone", needs.microphone, "Allow") {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in Task { @MainActor in needs.refresh() } }
                } else { needs.open("Microphone") }
            }
            row("cursorarrow.click.2", "Accessibility", needs.control, "Allow") { grant(.control) }
            row("rectangle.dashed.badge.record", "Screen Recording", needs.pictures, "Allow") { grant(.screen) }
            row("waveform", "Voice", needs.voice, needs.download.map { "\(Int($0 * 100)) %" } ?? "Get · 460 MB") { needs.fetchVoice() }
            HStack(spacing: 14) {
                icon("key.fill", needs.key)
                if needs.key { Text("Fireworks").font(.system(size: 15, weight: .medium)); Spacer(); check }
                else {
                    SecureField("Fireworks key", text: $key).textFieldStyle(.plain).font(.system(size: 15)).onSubmit(save)
                    if !key.isEmpty { pill("Save", save) }
                }
            }
            .padding(.vertical, 7)
            if let p = needs.problem { Text(p).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 8) }
            Button(action: start) {
                Text("Start").font(.system(size: 16, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 48)
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor)).background(Color.primary, in: Capsule())
            }
            .buttonStyle(.plain).opacity(needs.ready ? 1 : 0.45).padding(.top, 22)
            .keyboardShortcut(.defaultAction)
        }
        .padding(28).padding(.top, 6)
        .frame(width: 400)
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: needs.ready)
        .onReceive(tick) { _ in if live { needs.refresh() } }
        .onAppear { if live { needs.refresh() } }
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        do { try ModelConfig.save(key: k); key = "" } catch { needs.problem = error.localizedDescription }
        needs.refresh()
    }
    private var check: some View { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary).padding(.trailing, 8) }
    private func icon(_ name: String, _ on: Bool) -> some View {
        Image(systemName: name).font(.system(size: 15, weight: .medium)).frame(width: 40, height: 40)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    private func pill(_ t: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Text(t).font(.system(size: 13.5, weight: .medium)).monospacedDigit().padding(.horizontal, 14).frame(height: 32).background(Color.primary.opacity(0.08), in: Capsule()) }.buttonStyle(.plain)
    }
    private func row(_ symbol: String, _ name: String, _ on: Bool, _ action: String, _ go: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            icon(symbol, on)
            Text(name).font(.system(size: 15, weight: .medium))
            Spacer()
            if on { check } else { pill(action, go) }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine).accessibilityValue(on ? "Ready" : "Needed")
    }
}
