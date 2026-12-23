import CoreML
import FluidAudio
import Foundation

/// Speech to text on this Mac. Cohere Transcribe 2.0 Nano on the Neural Engine. No audio leaves the computer.
public final class Recognizer: @unchecked Sendable {
    public static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Screendive/Models/cohere-transcribe-2.0-nano")
    private static let host = "https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml/resolve/main/q8/"
    private static let bundles = ["cohere_encoder_v3", "cohere_decoder_cache_external_v5_int8", "cohere_cross_kv"]
    private static let parts = ["coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin", "analytics/coremldata.bin"]

    private static let mode: CohereAsrConfig.TranscriptMode = ProcessInfo.processInfo.environment["SCREENDIVE_VERBATIM"] != nil ? .verbatim : .clean
    private let pipeline = CoherePipeline()
    private let models: CoherePipeline.LoadedModels

    public static var isDownloaded: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("ready").path) }

    /// Downloads about 460 MB once. A partial download is finished on the next try.
    public static func download(to folder: URL = Recognizer.folder, progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        let files = bundles.flatMap { b in parts.map { "\(b).mlmodelc/\($0)" } } + ["vocab.json"]
        var sizes: [String: Int64] = [:]
        for f in files {
            var r = URLRequest(url: URL(string: host + f)!)
            r.httpMethod = "HEAD"
            let (_, resp) = try await URLSession.shared.data(for: r)
            guard let h = resp as? HTTPURLResponse else { continue }
            if h.statusCode == 200 { sizes[f] = Int64(h.value(forHTTPHeaderField: "x-linked-size") ?? "") ?? h.expectedContentLength }
            else if h.statusCode != 404 { throw ToolError("The speech model server answered \(h.statusCode).") }
        }
        let total = Double(max(1, sizes.values.reduce(0, +)))
        var done: Int64 = 0
        for f in files {
            guard let size = sizes[f] else { continue }
            let to = folder.appendingPathComponent(f)
            let have = (try? fm.attributesOfItem(atPath: to.path))?[.size] as? Int64
            if have != size {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                let base = done
                let watch = Progressing { progress((Double(base) + Double($0)) / total) }
                let (tmp, resp) = try await URLSession.shared.download(from: URL(string: host + f)!, delegate: watch)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ToolError("The speech model download failed. Try again.") }
                try? fm.removeItem(at: to)
                try fm.moveItem(at: tmp, to: to)
            }
            done += size
            progress(Double(done) / total)
        }
        fm.createFile(atPath: folder.appendingPathComponent("ready").path, contents: nil)
    }

    private final class Progressing: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let report: @Sendable (Int64) -> Void
        init(_ r: @escaping @Sendable (Int64) -> Void) { report = r }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) { report(totalBytesWritten) }
    }

    public init(folder: URL = Recognizer.folder) async throws {
        models = try await CoherePipeline.loadModels(encoderDir: folder, decoderDir: folder, vocabDir: folder, model: .transcribe2Nano, wordTimestamps: false)
        _ = try? await transcribe([Float](repeating: 0.0001, count: 16_000))   // first run compiles for the Neural Engine
    }

    /// The first answer wins.
    private final class First: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<String, Error>?
        init(_ c: CheckedContinuation<String, Error>) { waiting = c }
        func answer(_ r: Result<String, Error>) { let c = lock.withLock { defer { waiting = nil }; return waiting }; c?.resume(with: r) }
    }

    /// `language` nil lets the model decide between the languages it knows.
    /// When memory is short, Core ML can hang for most of a minute while it rebuilds a model. A second try usually gets through.
    public func transcribe(_ samples: [Float], language: String? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { c in
            let first = First(c)
            let main = Task { do { first.answer(.success(try await self.once(samples, language))) } catch { first.answer(.failure(error)) } }
            let spare = Task {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                if let t = try? await self.once(samples, language) { first.answer(.success(t)) }
            }
            Task { _ = await main.value; spare.cancel() }
            Task { try? await Task.sleep(nanoseconds: 15_000_000_000); first.answer(.failure(ToolError("The voice model doesn't answer. Your Mac may be short of memory."))) }
        }
    }

    private func once(_ samples: [Float], _ language: String?) async throws -> String {
        // Very short clips recognize better with a little silence around them.
        let pad = [Float](repeating: 0, count: 3_200)
        let r = try await pipeline.transcribe(audio: pad + samples + pad, models: models,
                                              language: language.flatMap { CohereAsrConfig.Language(rawValue: $0) }, transcriptMode: Self.mode)
        return r.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
