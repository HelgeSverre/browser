import DOM
import JavaScript

extension ScriptBridge {
    func installClick(on prototype: JSHostInterface) {
        prototype.method("click", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try wrappedElement(from: receiver)
            guard node.namespace == .html else { throw JSError.type("Expected an HTMLElement") }
            try node.click()
            return .undefined
        }
    }

    func installInputPrototype(_ prototype: JSHostInterface, kind: WebInterface) {
        func input(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            try bridge.wrappedElement(receiver, as: kind)
        }

        func property(
            _ name: String,
            reflectsAttribute: Bool = true,
            get: @escaping (Node) -> JSValue,
            set: @escaping (JSContext, Node, JSValue) throws -> Void
        ) {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return try get(input(self, receiver))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try input(self, receiver)
                    try set(context, node, value)
                    if reflectsAttribute { needsLayout = true }
                }
            )
        }

        prototype.getter("form") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(input(self, receiver).formOwner)
        }
        property(
            "value",
            reflectsAttribute: false,
            get: { [weak self] node in
                if node.tag == "input", node.inputType == "file",
                    let first = self?.selectedFiles?(node).first
                {
                    return .string("C:\\fakepath\\\(first.name)")
                }
                return .domString(node.domControlValue)
            },
            set: { [weak self] context, node, value in
                let text: DOMString
                if case .null = value { text = "" } else { text = try context.domString(value) }
                guard node.setDOMControlValue(text) else {
                    throw JSHostException("InvalidStateError", "A file input can only be cleared by script")
                }
                if node.tag == "input", node.inputType == "file", text == "" {
                    self?.clearSelectedFiles?(node)
                }
            }
        )
        property(
            "defaultValue",
            get: { .domString($0.defaultControlValue) },
            set: { context, node, value in node.defaultControlValue = try context.domString(value) }
        )
        reflectBoolean("disabled", on: prototype, kind: kind)
        reflectBoolean("readOnly", attribute: "readonly", on: prototype, kind: kind)
        reflectString("name", on: prototype, kind: kind)
        reflectString("placeholder", on: prototype, kind: kind)
        installTextSelection(on: prototype, input: input)
        guard kind == .webHTMLInputElement else {
            prototype.getter("type") { [weak self] receiver in
                guard let self else { return .undefined }
                _ = try input(self, receiver)
                return .string("textarea")
            }
            return
        }
        installSubmissionAttributes(prototype, kind: kind)
        let readOnlyTypes: Set<String> = [
            "text", "search", "url", "tel", "email", "password",
            "date", "month", "week", "time", "datetime-local", "number",
        ]
        prototype.method("showPicker", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try input(self, receiver)
            let readOnly = readOnlyTypes.contains(node.inputType) && node["readonly"] != nil
            guard !node.isDisabledFormControl, !readOnly else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot show picker for a disabled or read-only input"
                )
            }
            guard windowDocument.consumeActivation(at: timers.now()) else {
                throw JSHostException("NotAllowedError", "showPicker() requires transient user activation")
            }
            return .undefined
        }
        for (name, key) in [("checked", \Node.inputChecked), ("indeterminate", \Node.inputIndeterminate)] {
            property(
                name,
                reflectsAttribute: false,
                get: { .boolean($0[keyPath: key]) },
                set: { _, node, value in node[keyPath: key] = value.isTruthy }
            )
        }
        property(
            "valueAsNumber",
            reflectsAttribute: false,
            get: { .number($0.controlNumber) },
            set: { context, node, value in
                let number = try context.number(value)
                guard !number.isInfinite else { throw JSError.type("Infinite input value") }
                switch node.inputType {
                case "range", "number":
                    node.setControlValue(number.isNaN ? "" : try context.string(.number(number)))
                case "month": node.setControlMonths(number)
                case "date", "week", "time", "datetime-local": node.setControlTime(number)
                default:
                    throw JSHostException("InvalidStateError", "This input does not support numeric values")
                }
            }
        )
        let dateTypes: Set<String> = ["date", "month", "week", "time"]
        property(
            "valueAsDate",
            reflectsAttribute: false,
            get: { [weak context] node in
                guard dateTypes.contains(node.inputType), let time = node.controlTime, let context else {
                    return .null
                }
                return .object(context.makeDate(milliseconds: time))
            },
            set: { _, node, value in
                guard dateTypes.contains(node.inputType) else {
                    throw JSHostException("InvalidStateError", "This input does not support dates")
                }
                switch value {
                case .null, .undefined: node.setControlValue("")
                case .object(let object):
                    guard let time = object.dateValue else { fallthrough }
                    node.setControlTime(time)
                default: throw JSError.type("Expected a Date or null")
                }
            }
        )
        for (name, sign) in [("stepUp", 1), ("stepDown", -1)] {
            prototype.method(name, length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try input(self, receiver)
                let count: Int
                switch arguments.first {
                case nil, .undefined: count = 1
                case let value?: count = Int(try context.int32(value))
                }
                if node.stepControlValue(by: count * sign) { return .undefined }
                let range = node.rangeValue
                guard node.isRangeInput, range.step != nil else {
                    throw JSHostException("InvalidStateError", "This input does not support stepping")
                }
                if range.minimum <= range.maximum {
                    node.setControlValue(String(range.advanced(by: count * sign)))
                }
                return .undefined
            }
        }
        reflectBoolean("defaultChecked", attribute: "checked", on: prototype, kind: kind)
        reflectBoolean("multiple", on: prototype, kind: kind)
        for name in ["min", "max", "step"] { reflectString(name, on: prototype, kind: kind) }
        let filesSlot = JSHostSlot("files")
        prototype.getter("files") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try input(self, receiver)
            guard node.inputType == "file", case .object(let object) = receiver else { return .null }
            let files = selectedFiles?(node) ?? []
            let id = ObjectIdentifier(node)
            if let cached = filesSlot[object], cachedFileSnapshots[id] == files { return cached }
            let list = JSValue.object(makeFileList(for: files))
            filesSlot[object] = list
            cachedFileSnapshots[id] = files
            return list
        }
        property(
            "type",
            get: { .string($0.inputType) },
            set: { context, node, value in
                node.updateAttribute(QualifiedName("type"), value: try context.domString(value))
            }
        )
    }

    private func installTextSelection(
        on prototype: JSHostInterface,
        input: @escaping (ScriptBridge, JSValue) throws -> Node
    ) {
        func offset(_ context: JSContext, _ value: JSValue) throws -> Int {
            Int(UInt32(bitPattern: try context.int32(value)))
        }

        func direction(_ context: JSContext, _ value: JSValue) throws -> TextControlSelection.Direction {
            TextControlSelection.Direction(rawValue: try context.string(value)) ?? .none
        }

        func selection(_ node: Node) throws -> TextControlSelection {
            guard let selection = node.exposedTextSelection else {
                throw JSHostException("InvalidStateError", "This input does not support text selection")
            }
            return selection
        }

        for name in ["selectionStart", "selectionEnd", "selectionDirection"] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    guard let current = try input(self, receiver).exposedTextSelection else { return .null }
                    switch name {
                    case "selectionStart": return .number(Double(current.range.lowerBound))
                    case "selectionEnd": return .number(Double(current.range.upperBound))
                    default: return .string(current.direction.rawValue)
                    }
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try input(self, receiver)
                    // Conversion can run script that changes the type or selection.
                    if name == "selectionDirection" {
                        let newDirection = try direction(context, value)
                        let current = try selection(node)
                        node.textSelection = TextControlSelection(
                            range: current.range,
                            direction: newDirection
                        )
                    } else {
                        let index = try offset(context, value)
                        let current = try selection(node)
                        let start = name == "selectionStart" ? index : current.range.lowerBound
                        let end = name == "selectionStart" ? max(index, current.range.upperBound) : index
                        node.setTextSelection(start: start, end: end, direction: current.direction)
                    }
                }
            )
        }
        prototype.method("select", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try input(self, receiver).setTextSelection(start: 0, end: Int.max)
            return .undefined
        }
        prototype.method("setSelectionRange", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try input(self, receiver)
            guard arguments.count >= 2 else { throw JSError.type("Missing selection offsets") }
            let start = try offset(context, arguments[0])
            let end = try offset(context, arguments[1])
            let newDirection = arguments.count > 2 ? try direction(context, arguments[2]) : .none
            _ = try selection(node)
            node.setTextSelection(start: start, end: end, direction: newDirection)
            return .undefined
        }
        prototype.method("setRangeText", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try input(self, receiver)
            guard arguments.count == 1 || arguments.count >= 3 else {
                throw JSError.type("Expected replacement text and an optional pair of offsets")
            }
            let replacement = try context.domString(arguments[0])
            let range: Range<Int>
            var mode = TextControlSelection.Mode.preserve
            if arguments.count == 1 {
                range = try selection(node).range
            } else {
                let start = try offset(context, arguments[1])
                let end = try offset(context, arguments[2])
                switch arguments.dropFirst(3).first {
                case nil, .undefined?: break
                case let value?:
                    guard let choice = TextControlSelection.Mode(rawValue: try context.string(value))
                    else { throw JSError.type("Invalid text selection mode") }
                    mode = choice
                }
                _ = try selection(node)
                guard start <= end else {
                    // The dirty flag is set even if the range is invalid.
                    node.setDOMControlValue(node.domControlValue)
                    throw JSHostException("IndexSizeError", "Start exceeds end")
                }
                range = start..<end
            }
            node.replaceControlText(replacement, in: range, mode: mode)
            return .undefined
        }
    }
}
