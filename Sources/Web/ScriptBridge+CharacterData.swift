import DOM
import JavaScript

extension ScriptBridge {
    private func characterData(_ receiver: JSValue, textOnly: Bool = false) throws -> Node {
        let node = try wrappedNode(from: receiver)
        guard textOnly ? node.isText : node.isCharacterData else {
            throw JSError.type(textOnly ? "Expected Text" : "Expected CharacterData")
        }
        return node
    }

    private func unsignedLong(_ value: JSValue) throws -> Int {
        Int(UInt32(bitPattern: try context.int32(value)))
    }

    private func dataRange(in node: Node, offset: Int, count: Int) throws -> Range<Int> {
        let length = node.domData.utf16Count
        guard offset <= length else {
            throw JSHostException("IndexSizeError", "Offset exceeds the character data length")
        }
        return offset..<(offset + min(count, length - offset))
    }

    private func characterDataDidChange(on node: Node) {
        if let style = node.enclosingStyleElement {
            resetStyleElementRules(for: style)
        }
        invalidateLayout(rendering: node)
    }

    func installCharacterData(on prototype: JSHostInterface) {
        let bridgeRef = selfRef
        prototype.accessor(
            "data",
            get: { receiver in
                try bridgeRef.withBridge { bridge in
                    .domString(try bridge.characterData(receiver).domData)
                } ?? .undefined
            },
            set: { receiver, value in
                try bridgeRef.withBridge { bridge in
                    let node = try bridge.characterData(receiver)
                    if case .null = value {
                        node.domData = ""
                    } else {
                        node.domData = try bridge.context.domString(value)
                    }
                    bridge.characterDataDidChange(on: node)
                }
            }
        )
        prototype.getter("length") { receiver in
            try bridgeRef.withBridge { bridge in
                .number(Double(try bridge.characterData(receiver).domData.utf16Count))
            } ?? .undefined
        }
        for (method, length) in [
            ("substringData", 2), ("appendData", 1), ("insertData", 2), ("deleteData", 2), ("replaceData", 3),
        ] {
            prototype.method(method, length: length) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try characterData(receiver)
                guard arguments.count >= length else { throw JSError.type("Missing argument to \(method)") }
                // Complete conversion before checking offsets. Hooks can change the data.
                if method == "appendData" {
                    try node.appendData(context.domString(arguments[0]))
                } else {
                    let offset = try unsignedLong(arguments[0])
                    let count = method == "insertData" ? 0 : try unsignedLong(arguments[1])
                    let data: DOMString
                    switch method {
                    case "insertData", "replaceData": data = try context.domString(arguments[length - 1])
                    default: data = ""
                    }
                    let range = try dataRange(in: node, offset: offset, count: count)
                    if method == "substringData" { return .domString(node.domData.substring(range)) }
                    node.replaceData(offset: range.lowerBound, count: range.count, with: data)
                }
                characterDataDidChange(on: node)
                return .undefined
            }
        }
    }

    func installText(on prototype: JSHostInterface) {
        prototype.getter("wholeText") { [weak self] receiver in
            guard let self else { return .undefined }
            return .domString(try characterData(receiver, textOnly: true).wholeText)
        }
        prototype.method("splitText", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try characterData(receiver, textOnly: true)
            guard let value = arguments.first else { throw JSError.type("Missing offset") }
            let offset = try unsignedLong(value)
            let range = try dataRange(in: node, offset: offset, count: .max)
            let tail = try node.splitText(offset: range.lowerBound) { tail, parent, next in
                try self.insertChildren([tail], into: parent, at: .before(next))
            }
            characterDataDidChange(on: node)
            return wrap(tail)
        }
    }
}
