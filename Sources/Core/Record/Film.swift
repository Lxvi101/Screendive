import AVFoundation
import AppKit
import ScreenCaptureKit

/// A small film of the screen with the voice on it. A still screen costs next to nothing, and long quiet stretches are skipped.
final class Film: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let writer: AVAssetWriter
    private let picture: AVAssetWriterInput, sound: AVAssetWriterInput
    private let queue = DispatchQueue(label: "screendive.film", qos: .utility)
    private let ended: @Sendable (String) -> Void
    private var stream: SCStream!
    private var latest: CMSampleBuffer?, last = CMTime.invalid
    private var until = Date.distantPast, closed = false
    private(set) var began = Date()
    private static let quiet: TimeInterval = 20

    init(_ url: URL, ended: @escaping @Sendable (String) -> Void) async throws {
        self.ended = ended
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mouse = CGEvent(source: nil)?.location ?? .zero
        guard let display = content.displays.first(where: { $0.frame.contains(mouse) }) ?? content.displays.first else { throw ToolError("There is no display to film.") }
        let scale = min(1, 1920 / display.frame.width)
        let w = Int(display.frame.width * scale) & ~1, h = Int(display.frame.height * scale) & ~1
        let c = SCStreamConfiguration()
        c.width = w; c.height = h
        c.minimumFrameInterval = CMTime(value: 1, timescale: 8)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.queueDepth = 5
        c.showsCursor = true
        c.captureMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        writer = try AVAssetWriter(url: url, fileType: .mp4)
        // Written in pieces, so a crash costs the last seconds and not the whole film.
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_200_000, AVVideoMaxKeyFrameIntervalDurationKey: 4, AVVideoExpectedSourceFrameRateKey: 8, AVVideoAllowFrameReorderingKey: false] as [String: Any]])
        sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: 44_100, AVEncoderBitRateKey: 64_000])
        picture.expectsMediaDataInRealTime = true
        sound.expectsMediaDataInRealTime = true
        super.init()
        writer.add(picture)
        if c.captureMicrophone { writer.add(sound) }
        stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: c, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if c.captureMicrophone { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        guard writer.startWriting() else { throw writer.error ?? ToolError("The film couldn't be started.") }
        awake()
        try await stream.startCapture()
        // The first picture sets the clock.
        for _ in 0..<100 { if queue.sync(execute: { last.isValid }) { return }; try? await Task.sleep(nanoseconds: 10_000_000) }
        throw ToolError("macOS sent no picture.")
    }

    /// Something is going on, so keep filming.
    func awake() {
        queue.async { [self] in
            let slept = until < Date()
            until = Date().addingTimeInterval(Self.quiet)
            if slept, last.isValid { repeatLatest() }
        }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !closed, b.isValid, writer.status == .writing else { return }
        if type == .microphone {
            if last.isValid, sound.isReadyForMoreMediaData { sound.append(b) }
            return
        }
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int).flatMap(SCFrameStatus.init) == .complete else { return }
        let at = b.presentationTimeStamp
        if !last.isValid {
            writer.startSession(atSourceTime: at)
            began = Date().addingTimeInterval(-CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), at).seconds)
        }
        latest = b
        guard Date() < until else { return }
        add(b, at)
    }

    private func add(_ b: CMSampleBuffer, _ at: CMTime) {
        guard picture.isReadyForMoreMediaData, !last.isValid || CMTimeCompare(at, last) > 0 else { return }
        if picture.append(b) { last = at }
    }

    /// macOS only sends a picture when something changed, so the last one stands for the time since.
    private func repeatLatest() {
        guard let latest, writer.status == .writing else { return }
        let at = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: at, decodeTimeStamp: .invalid), copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: latest, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy)
        if let copy { add(copy, at) }
    }

    func stream(_ s: SCStream, didStopWithError e: Error) {
        ended(e.localizedDescription)
        Task { await finish() }
    }

    func finish() async {
        let go = queue.sync { () -> Bool in
            guard !closed else { return false }
            repeatLatest()
            closed = true
            latest = nil
            guard writer.status == .writing else { return false }
            picture.markAsFinished()
            sound.markAsFinished()
            return true
        }
        try? await stream.stopCapture()
        if go { await writer.finishWriting() }
    }
}
