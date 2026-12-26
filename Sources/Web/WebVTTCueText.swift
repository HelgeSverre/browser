import DOM

/// A node of the tree that WebVTT §6.1 ("WebVTT cue text parsing rules") builds from cue text.
enum WebVTTCueTextNode: Equatable {
    case text(String)
    case element(WebVTTCueTextElement)
    /// An inline timestamp, already serialized as `hh:mm:ss.ttt`.
    case timestamp(String)
}

struct WebVTTCueTextElement: Equatable {
    enum Kind: Equatable {
        case classSpan, italic, bold, underline, ruby, rubyText, voice, language
    }

    var kind: Kind
    var classes: [String] = []
    /// The voice name of a `<v>` tag or the language tag of a `<lang>` tag.
    var annotation = ""
    var children: [WebVTTCueTextNode] = []
}

/// Parses cue payload text into the WebVTT cue text tree and converts it to DOM nodes for
/// `VTTCue.getCueAsHTML()`.
enum WebVTTCueText {
    static func parse(_ input: String) -> [WebVTTCueTextNode] {
        var tokenizer = Tokenizer(Array(input.unicodeScalars))
        // `open[0]` is the root; every later entry is an element whose end tag has not been seen.
        var open: [WebVTTCueTextElement] = [WebVTTCueTextElement(kind: .classSpan)]

        func append(_ node: WebVTTCueTextNode) { open[open.count - 1].children.append(node) }
        func closeCurrent() {
            let finished = open.removeLast()
            append(.element(finished))
        }

        while let token = tokenizer.next() {
            switch token {
            case .text(let text):
                append(.text(text))
            case .timestamp(let value):
                if let timestamp = serializedTimestamp(value) { append(.timestamp(timestamp)) }
            case .start(let name, let classes, let annotation):
                let kind: WebVTTCueTextElement.Kind
                switch name {
                case "c": kind = .classSpan
                case "i": kind = .italic
                case "b": kind = .bold
                case "u": kind = .underline
                case "ruby": kind = .ruby
                case "rt":
                    guard open.count > 1, open[open.count - 1].kind == .ruby else { continue }
                    kind = .rubyText
                case "v": kind = .voice
                case "lang": kind = .language
                default: continue
                }
                let takesAnnotation = kind == .voice || kind == .language
                open.append(
                    WebVTTCueTextElement(
                        kind: kind,
                        classes: classes,
                        annotation: takesAnnotation ? annotation : ""
                    )
                )
            case .end(let name):
                guard open.count > 1 else { continue }
                if name == "ruby", open[open.count - 1].kind == .rubyText { closeCurrent() }
                if open.count > 1, tagName(of: open[open.count - 1].kind) == name { closeCurrent() }
            }
        }
        while open.count > 1 { closeCurrent() }
        return open[0].children
    }

    /// Builds a `DocumentFragment` for `nodes`, owned by `document`.
    static func fragment(for nodes: [WebVTTCueTextNode], document: Node) -> Node {
        let fragment = Node.documentFragment()
        fragment.ownerDocument = document
        for node in nodes { fragment.append(domNode(for: node, document: document)) }
        return fragment
    }

    private static func domNode(for node: WebVTTCueTextNode, document: Node) -> Node {
        let result: Node
        switch node {
        case .text(let text):
            result = Node(tag: "#text", data: text)
        case .timestamp(let timestamp):
            // The target is a valid XML name and the data cannot contain `?>`.
            if let instruction = try? document.createProcessingInstruction(
                target: .unicode("timestamp"),
                data: .unicode(timestamp)
            ) {
                return instruction
            }
            result = Node(tag: "#text", data: "")
        case .element(let element):
            var attributes: [String: String] = [:]
            let tag: String
            switch element.kind {
            case .classSpan: tag = "span"
            case .italic: tag = "i"
            case .bold: tag = "b"
            case .underline: tag = "u"
            case .ruby: tag = "ruby"
            case .rubyText: tag = "rt"
            case .voice:
                tag = "span"
                attributes["title"] = element.annotation
            case .language:
                tag = "span"
                attributes["lang"] = element.annotation
            }
            if !element.classes.isEmpty { attributes["class"] = element.classes.joined(separator: " ") }
            result = Node(tag: tag, attributes: attributes)
            for child in element.children { result.append(domNode(for: child, document: document)) }
        }
        result.ownerDocument = document
        return result
    }

    private static func tagName(of kind: WebVTTCueTextElement.Kind) -> String {
        switch kind {
        case .classSpan: "c"
        case .italic: "i"
        case .bold: "b"
        case .underline: "u"
        case .ruby: "ruby"
        case .rubyText: "rt"
        case .voice: "v"
        case .language: "lang"
        }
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
            enum State { case tag, startClass, annotation, end, timestamp }
            var state = State.tag
            while position < input.count {
                let scalar = input[position]
                position += 1
                switch state {
                case .tag:
                    switch scalar {
                    case "\t", "\u{0C}", " ": state = .annotation
                    case "\n":
                        buffer = "\n"
                        state = .annotation
                    case ".": state = .startClass
                    case "/": state = .end
                    case ">": return .start(name: name, classes: [], annotation: "")
                    case "0"..."9":
                        name = String(scalar)
                        state = .timestamp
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
                    if scalar == ">" {
                        return .start(name: name, classes: classes, annotation: Self.collapsed(buffer))
                    }
                    buffer.unicodeScalars.append(scalar)
                case .end:
                    if scalar == ">" { return .end(name: name) }
                    name.unicodeScalars.append(scalar)
                case .timestamp:
                    if scalar == ">" { return .timestamp(name) }
                    name.unicodeScalars.append(scalar)
                }
            }
            switch state {
            case .tag: return .start(name: name, classes: [], annotation: "")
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
