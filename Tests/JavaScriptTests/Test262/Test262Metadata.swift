import Foundation

/// The YAML front matter of a Test262 test file, as described by Test262's INTERPRETING.md.
struct Test262Metadata: Equatable {
    struct Negative: Equatable {
        var phase: String
        var type: String
    }

    var flags: Set<String> = []
    var includes: [String] = []
    var features: [String] = []
    var negative: Negative?

    init() {}

    /// Reads the block between `/*---` and `---*/`. Test262 front matter uses a small YAML subset:
    /// scalars, inline lists, block lists and one level of nested mapping.
    init(source: String) {
        guard let start = source.range(of: "/*---"),
            let end = source.range(of: "---*/", range: start.upperBound..<source.endIndex)
        else { return }

        var topLevelKey = ""
        var negativePhase: String?
        var negativeType: String?
        let block = source[start.upperBound..<end.lowerBound]
        for rawLine in block.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let isIndented = line.first == " " || line.first == "\t"

            if trimmed.hasPrefix("- ") {
                let item = Test262Metadata.scalar(String(trimmed.dropFirst(2)))
                append(item, to: topLevelKey)
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon])
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if isIndented {
                guard topLevelKey == "negative" else { continue }
                if key == "phase" { negativePhase = Test262Metadata.scalar(value) }
                if key == "type" { negativeType = Test262Metadata.scalar(value) }
                continue
            }
            topLevelKey = key
            if value.hasPrefix("["), value.hasSuffix("]") {
                for item in value.dropFirst().dropLast().split(separator: ",") {
                    append(Test262Metadata.scalar(String(item)), to: key)
                }
            }
        }
        if let negativePhase, let negativeType {
            negative = Negative(phase: negativePhase, type: negativeType)
        }
    }

    private mutating func append(_ item: String, to key: String) {
        guard !item.isEmpty else { return }
        switch key {
        case "flags": flags.insert(item)
        case "includes": includes.append(item)
        case "features": features.append(item)
        default: break
        }
    }

    private static func scalar(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
}
