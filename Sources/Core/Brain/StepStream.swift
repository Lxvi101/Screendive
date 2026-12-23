import Foundation

/// Pulls finished steps out of a JSON argument string while it is still arriving,
/// so the first click can happen before the model has written the last one.
public struct StepStream {
    private var buffer: [Character] = []
    private var scan = 0, depth = 0, start: Int?
    private var inString = false, escaped = false
    public private(set) var raw = ""

    public init() {}

    public mutating func feed(_ s: String) -> [Step] {
        raw += s
        buffer.append(contentsOf: s)
        var out: [Step] = []
        while scan < buffer.count {
            let c = buffer[scan]
            defer { scan += 1 }
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"": inString = true
            case "{":
                depth += 1
                if depth == 2 { start = scan }   // depth 1 is the arguments object itself
            case "}":
                if depth == 2, let from = start {
                    if let data = String(buffer[from...scan]).data(using: .utf8),
                       let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let step = Step(d) { out.append(step) }
                    start = nil
                }
                depth -= 1
            default: break
            }
        }
        return out
    }
}
