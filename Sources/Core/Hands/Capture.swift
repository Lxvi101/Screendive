// Adapted from Wink (github.com/Lxvi101/Wink, MIT, Copyright (c) 2025 Peter Steinberger). See NOTICES.md.
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

private final class Box<T>: @unchecked Sendable { var result: Result<T, Error>?; let lock = NSLock() }

struct WindowShot {
    let image: CGImage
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

    func capture(windowID: CGWindowID, frame full: CGRect, area: CGRect? = nil, maxDimension: CGFloat, quality: CGFloat, patience: TimeInterval = 2.5) throws -> WindowShot {
        guard let window = try window(id: windowID) else {
            throw ToolError("window \(windowID) is not capturable (minimised, closed or on another space)")
        }
        let frame = area ?? full
        let longest = max(frame.width, frame.height)
        // A part of the window may be enlarged up to the screen's real resolution.
        let scale = area == nil ? min(1, maxDimension / longest) : min(3, maxDimension / longest)
        let config = SCStreamConfiguration()
        if let area { config.sourceRect = CGRect(x: area.minX - full.minX, y: area.minY - full.minY, width: area.width, height: area.height) }
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = area == nil ? .nominal : .best
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let image = try blocking(patience) { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError("could not create JPEG encoder")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("JPEG encoding failed") }
        return WindowShot(image: image, jpeg: data as Data, pixelWidth: image.width, pixelHeight: image.height,
                          scale: CGFloat(image.width) / max(frame.width, 1))
    }
}

/// Reads colours off a picture. In a seat plan or a calendar, colour is often the only sign that something is taken.
struct Pixels {
    private let data: [UInt8], width: Int, height: Int
    init?(_ image: CGImage) {
        width = image.width; height = image.height
        var d = [UInt8](repeating: 0, count: width * height * 4)
        let ok = d.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard ok else { return nil }
        data = d
    }

    /// The most common colour in the middle of an area, so a label or an icon on it doesn't matter.
    func colour(_ r: CGRect) -> String? {
        let a = r.insetBy(dx: r.width * 0.22, dy: r.height * 0.22)
        var count: [Int: (n: Int, r: Int, g: Int, b: Int)] = [:]
        for j in 0..<7 { for i in 0..<7 {
            let x = Int(a.minX + a.width * CGFloat(i) / 6), y = Int(a.minY + a.height * CGFloat(j) / 6)
            guard x >= 0, y >= 0, x < width, y < height else { continue }
            let k = (y * width + x) * 4, c = (Int(data[k]), Int(data[k + 1]), Int(data[k + 2]))
            let key = (c.0 / 24) << 10 | (c.1 / 24) << 5 | c.2 / 24, o = count[key] ?? (0, 0, 0, 0)
            count[key] = (o.n + 1, o.r + c.0, o.g + c.1, o.b + c.2)
        } }
        guard let m = count.values.max(by: { $0.n < $1.n }) else { return nil }
        return Self.name(m.r / m.n, m.g / m.n, m.b / m.n)
    }

    static func name(_ r: Int, _ g: Int, _ b: Int) -> String {
        let hi = max(r, g, b), lo = min(r, g, b), d = hi - lo
        if d < 22 || (hi > 0 && d * 100 / hi < 12) { return hi > 238 ? "white" : hi > 185 ? "light-grey" : hi > 95 ? "grey" : hi > 40 ? "dark-grey" : "black" }
        var h = 0.0
        if hi == r { h = Double(g - b) / Double(d) } else if hi == g { h = 2 + Double(b - r) / Double(d) } else { h = 4 + Double(r - g) / Double(d) }
        h = (h * 60 + 360).truncatingRemainder(dividingBy: 360)
        let base = h < 14 || h >= 345 ? "red" : h < 48 ? "orange" : h < 68 ? "yellow" : h < 165 ? "green" : h < 198 ? "turquoise" : h < 252 ? "blue" : h < 290 ? "purple" : "pink"
        return hi < 105 ? "dark-" + base : d * 100 / hi < 38 ? "light-" + base : base
    }
}
