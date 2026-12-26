import DOM

/// Parses cue payload text with the WebVTT cue text parsing rules (WebVTT §6.1) and builds the
/// DOM tree of `VTTCue.getCueAsHTML()` (§6.4).
///
/// The parser keeps its open elements on an explicit stack, so nesting depth has no limit.
enum WebVTTCueText {
    static func fragment(parsing input: String, document: Node) -> Node {
        let fragment = Node.documentFragment()
        fragment.ownerDocument = document
        var tokenizer = Tokenizer(Array(input.unicodeScalars))
        // The elements whose end tag has not been seen, innermost last; `current` is the one
        // that receives new children.
        var open: [(node: Node, tag: String)] = []
        var current = fragment

        func closeCurrent() {
            open.removeLast()
            current = open.last?.node ?? fragment
        }

        func adopt(_ node: Node) -> Node {
            node.ownerDocument = document
            current.append(node)
            return node
        }

        while let token = tokenizer.next() {
            switch token {
            case .text(let text):
                _ = adopt(Node(tag: "#text", data: text))
            case .timestamp(let value):
                guard let timestamp = serializedTimestamp(value),
                    let instruction = try? document.createProcessingInstruction(
                        target: .unicode("timestamp"),
                        data: .unicode(timestamp)
                    )
                else { continue }
                _ = adopt(instruction)
            case .start(let name, let classes, let annotation):
                var attributes: [String: String] = [:]
                let element: String
                switch name {
                case "c": element = "span"
                case "i", "b", "u", "ruby": element = name
                case "rt":
                    // Ruby text is only valid directly inside a ruby element.
                    guard open.last?.tag == "ruby" else { continue }
                    element = "rt"
                case "v":
                    element = "span"
                    attributes["title"] = annotation
                case "lang":
                    element = "span"
                    attributes["lang"] = annotation
                default: continue
                }
                if !classes.isEmpty { attributes["class"] = classes.joined(separator: " ") }
                current = adopt(Node(tag: element, attributes: attributes))
                open.append((current, name))
            case .end(let name):
                if name == "ruby", open.last?.tag == "rt" { closeCurrent() }
                if open.last?.tag == name { closeCurrent() }
            }
        }
        return fragment
    }

    /// Parses a WebVTT timestamp (`[hh:]mm:ss.ttt`) and serializes it as `hh:mm:ss.ttt`. The hours
    /// stay a digit string so that no number of digits overflows.
    private static func serializedTimestamp(_ value: String) -> String? {
        func isDigits(_ part: Substring, count: Int? = nil) -> Bool {
            !part.isEmpty && (count == nil || part.utf8.count == count)
                && part.utf8.allSatisfy { (0x30...0x39).contains($0) }
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let secondsAndMillis = parts[parts.count - 1].split(separator: ".", omittingEmptySubsequences: false)
        guard secondsAndMillis.count == 2, isDigits(secondsAndMillis[0], count: 2),
            isDigits(secondsAndMillis[1], count: 3), isDigits(parts[parts.count - 2], count: 2),
            Int(secondsAndMillis[0])! <= 59, Int(parts[parts.count - 2])! <= 59
        else { return nil }
        var hours = Substring("00")
        if parts.count == 3 {
            guard isDigits(parts[0]) else { return nil }
            hours = parts[0].drop { $0 == "0" }
            if hours.count < 2 { hours = Substring(String(repeating: "0", count: 2 - hours.count) + hours) }
        } else if Int(parts[0])! > 59 {
            return nil
        }
        return "\(hours):\(parts[parts.count - 2]):\(secondsAndMillis[0]).\(secondsAndMillis[1])"
    }

    private enum Token {
        case text(String)
        case start(name: String, classes: [String], annotation: String)
        case end(name: String)
        case timestamp(String)
    }

    /// The WebVTT cue text tokenizer of §6.1.
    private struct Tokenizer {
        private let input: [Unicode.Scalar]
        private var position = 0

        init(_ input: [Unicode.Scalar]) { self.input = input }

        mutating func next() -> Token? {
            guard position < input.count else { return nil }
            var result = ""
            while position < input.count {
                switch input[position] {
                case "&":
                    position += 1
                    result += escape()
                case "<":
                    if !result.isEmpty { return .text(result) }
                    position += 1
                    return tag()
                case let scalar:
                    result.unicodeScalars.append(scalar)
                    position += 1
                }
            }
            return .text(result)
        }

        /// Reads the rest of a character reference whose `&` was consumed.
        private mutating func escape() -> String {
            var buffer = "&"
            while position < input.count {
                let scalar = input[position]
                guard scalar.isASCIIAlphanumeric else { break }
                buffer.unicodeScalars.append(scalar)
                position += 1
            }
            guard position < input.count, input[position] == ";" else { return buffer }
            position += 1
            buffer += ";"
            switch buffer {
            case "&amp;": return "&"
            case "&lt;": return "<"
            case "&gt;": return ">"
            case "&lrm;": return "\u{200E}"
            case "&rlm;": return "\u{200F}"
            case "&nbsp;": return "\u{00A0}"
            default: return buffer
            }
        }

        private mutating func tag() -> Token {
            var name = ""
            var buffer = ""
            var classes: [String] = []
            enum State { case tag, startTag, startClass, annotation, end, timestamp }
            var state = State.tag
            while position < input.count {
                let scalar = input[position]
                position += 1
                switch state {
                case .tag:
                    switch scalar {
                    case "\t", "\n", "\u{0C}", " ": state = .annotation
                    case ".": state = .startClass
                    case "/": state = .end
                    case "0"..."9":
                        name = String(scalar)
                        state = .timestamp
                    case ">": return .start(name: "", classes: [], annotation: "")
                    default:
                        name = String(scalar)
                        state = .startTag
                    }
                case .startTag:
                    switch scalar {
                    case "\t", "\u{0C}", " ": state = .annotation
                    case "\n":
                        buffer = "\n"
                        state = .annotation
                    case ".": state = .startClass
                    case ">": return .start(name: name, classes: [], annotation: "")
                    default: name.unicodeScalars.append(scalar)
                    }
                case .startClass:
                    switch scalar {
                    case "\t", "\u{0C}", " ":
                        classes.append(buffer)
                        buffer = ""
                        state = .annotation
                    case "\n":
                        classes.append(buffer)
                        buffer = "\n"
                        state = .annotation
                    case ".":
                        classes.append(buffer)
                        buffer = ""
                    case ">":
                        classes.append(buffer)
                        return .start(name: name, classes: classes, annotation: "")
                    default: buffer.unicodeScalars.append(scalar)
                    }
                case .annotation:
                    switch scalar {
                    case "&": buffer += escape()
                    case ">": return .start(name: name, classes: classes, annotation: Self.collapsed(buffer))
                    default: buffer.unicodeScalars.append(scalar)
                    }
                case .end:
                    if scalar == ">" { return .end(name: name) }
                    name.unicodeScalars.append(scalar)
                case .timestamp:
                    if scalar == ">" { return .timestamp(name) }
                    name.unicodeScalars.append(scalar)
                }
            }
            switch state {
            case .tag: return .start(name: "", classes: [], annotation: "")
            case .startTag: return .start(name: name, classes: [], annotation: "")
            case .startClass:
                classes.append(buffer)
                return .start(name: name, classes: classes, annotation: "")
            case .annotation: return .start(name: name, classes: classes, annotation: Self.collapsed(buffer))
            case .end: return .end(name: name)
            case .timestamp: return .timestamp(name)
            }
        }

        /// Strips leading and trailing ASCII whitespace and collapses inner runs to one space.
        private static func collapsed(_ text: String) -> String {
            text.unicodeScalars.split(
                omittingEmptySubsequences: true,
                whereSeparator: { [" ", "\t", "\n", "\u{0C}", "\r"].contains($0) }
            ).map { String($0) }.joined(separator: " ")
        }
    }
}

extension Unicode.Scalar {
    fileprivate var isASCIIAlphanumeric: Bool {
        (0x30...0x39).contains(value) || (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
    }
}
