// Adapted from Wink (github.com/Lxvi101/Wink, MIT, Copyright (c) 2025 Peter Steinberger). See NOTICES.md.
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

private final class Box<T>: @unchecked Sendable { var result: Result<T, Error>?; let lock = NSLock() }

struct WindowShot {
    let jpeg: Data
    let pixelWidth: Int
    let pixelHeight: Int
    /// Screenshot pixels per screen point.
    let scale: CGFloat
}

/// Captures a single window (even when covered or in the background) with ScreenCaptureKit.
/// Shareable content is cached because enumerating it costs far more than the capture itself.
final class WindowCapturer: @unchecked Sendable {
    private var cached: SCShareableContent?
    private var cachedAt = Date.distantPast
    private let lock = NSLock()

    /// macOS sometimes never answers a capture request. Give up instead of holding the whole task.
    private func blocking<T>(_ limit: TimeInterval, _ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<T>(), done = DispatchSemaphore(value: 0)
        let task = Task.detached {
            let r: Result<T, Error>
            do { r = .success(try await work()) } catch { r = .failure(error) }
            box.lock.withLock { box.result = r }
            done.signal()
        }
        guard done.wait(timeout: .now() + limit) == .success, let r = box.lock.withLock({ box.result }) else {
            task.cancel()
            throw ToolError("macOS took too long to capture the window")
        }
        return try r.get()
    }

    /// Listing every window is the slow part, so a window that was seen once is reused.
    private func window(id: CGWindowID) throws -> SCWindow? {
        lock.lock(); defer { lock.unlock() }
        if Date().timeIntervalSince(cachedAt) < 120, let hit = cached?.windows.first(where: { $0.windowID == id }) { return hit }
        let content = try blocking(4) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        cached = content
        cachedAt = Date()
        return content.windows.first(where: { $0.windowID == id })
    }

    func prewarm() {
        DispatchQueue.global(qos: .utility).async { _ = try? self.window(id: 0) }
    }

    func capture(windowID: CGWindowID, frame: CGRect, maxDimension: CGFloat, quality: CGFloat) throws -> WindowShot {
        guard let window = try window(id: windowID) else {
            throw ToolError("window \(windowID) is not capturable (minimised, closed or on another space)")
        }
        var scale: CGFloat = 1
        let longest = max(frame.width, frame.height)
        if longest > maxDimension { scale = maxDimension / longest }
        let config = SCStreamConfiguration()
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .nominal
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let image = try blocking(2.5) { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError("could not create JPEG encoder")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("JPEG encoding failed") }
        return WindowShot(jpeg: data as Data, pixelWidth: image.width, pixelHeight: image.height,
                          scale: CGFloat(image.width) / max(frame.width, 1))
    }
}
