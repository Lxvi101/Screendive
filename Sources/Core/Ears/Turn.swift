import CoreML
import Foundation

/// How long to stay quiet before a pause counts as the end.
///
/// Speech recognition puts a full stop at every pause, so punctuation says nothing. Two other signs do:
/// `tone` is how the voice sounded (a small model on this Mac), `sense` is whether the words need more (a one-word question to the agent's model).
/// The weights were fitted on 680 pauses in 300 real German and English conversations. There, 25% of turns used to be cut off, now 4%.
enum Turn {
    static func finished(tone: Double?, sense: Double?) -> Double? {
        func odds(_ p: Double) -> Double { let q = min(max(p, 1e-6), 1 - 1e-6); return min(6, max(-6, log(q / (1 - q)))) }
        guard let tone, let sense else { return nil }
        return 1 / (1 + exp(-(0.28 * odds(tone) + 0.35 * odds(sense) - 0.72)))
    }

    static func wait(tone: Double?, sense: Double?) -> Double {
        if let p = finished(tone: tone, sense: sense) { return p >= 0.8 ? 0.55 : p >= 0.25 ? 1.0 : p >= 0.08 ? 2.5 : 3.5 }
        if let sense { return sense >= 0.8 ? 0.6 : sense >= 0.3 ? 1.1 : 2.5 }
        // Without an answer about the words, tone alone isn't sure enough to be quick.
        if let tone { return tone >= 0.5 ? 0.9 : 1.6 }
        return 1.2
    }

    /// How long into the pause an answer about the words may take before tone decides alone.
    static func patience(tone: Double?) -> Double { (tone ?? 0) >= 0.95 ? 0.7 : 1.0 }
}

/// Smart Turn v3.2: hears from the melody of the last 8 seconds whether someone is done speaking. 23 languages, about 10 ms.
public final class TurnModel: @unchecked Sendable {
    public static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Screendive/Models/smart-turn-v3.2")
    private static let host = "https://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML/resolve/75f069717f500947195fa1945c46ddb472559cff/smart_turn.mlmodelc/"
    private static let files = ["coremldata.bin", "model.mil", "analytics/coremldata.bin", "weights/weight.bin"]
    private static let window = 128_000
    public static var isDownloaded: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("ready").path) }

    /// 17 MB, once.
    public static func download() async throws {
        let fm = FileManager.default
        for f in files {
            let to = folder.appendingPathComponent("smart_turn.mlmodelc/" + f)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (tmp, r) = try await URLSession.shared.download(from: URL(string: host + f)!)
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw ToolError("The turn model download failed.") }
            try? fm.removeItem(at: to)
            try fm.moveItem(at: tmp, to: to)
        }
        fm.createFile(atPath: folder.appendingPathComponent("ready").path, contents: nil)
    }

    private let model: MLModel
    public init() throws {
        let c = MLModelConfiguration()
        c.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: Self.folder.appendingPathComponent("smart_turn.mlmodelc"), configuration: c)
        _ = finished([Float](repeating: 0.0001, count: 16_000))
    }

    /// 0 means they'll go on, 1 means they're done.
    func finished(_ speech: [Float]) -> Double? {
        guard let input = try? MLMultiArray(shape: [1, NSNumber(value: Self.window)], dataType: .float32) else { return nil }
        let p = input.dataPointer.bindMemory(to: Float.self, capacity: Self.window), tail = speech.suffix(Self.window), empty = Self.window - tail.count
        p.update(repeating: 0, count: empty)
        tail.withUnsafeBufferPointer { if let b = $0.baseAddress { (p + empty).update(from: b, count: $0.count) } }
        guard let out = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input])) else { return nil }
        return out.featureValue(for: "probability")?.multiArrayValue?[0].doubleValue
    }
}
