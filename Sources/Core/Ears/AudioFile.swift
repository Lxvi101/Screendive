import AVFoundation

public enum AudioFile {
    /// 16 kHz mono samples from any audio file.
    public static func samples(_ url: URL) throws -> [Float] {
        let f = try AVAudioFile(forReading: url)
        guard let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return [] }
        try f.read(into: buf)
        if f.processingFormat == out { return Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength))) }
        guard let c = AVAudioConverter(from: f.processingFormat, to: out),
              let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: AVAudioFrameCount(Double(f.length) * 16_000 / f.processingFormat.sampleRate) + 64) else { return [] }
        var used = false
        c.convert(to: o, error: nil) { _, s in
            if used { s.pointee = .endOfStream; return nil }
            used = true; s.pointee = .haveData; return buf
        }
        return Array(UnsafeBufferPointer(start: o.floatChannelData![0], count: Int(o.frameLength)))
    }
}
