import Platform

extension JSValue {
    /// A preview for interactive hosts. Never invoke a JS getter, proxy
    /// trap or conversion hook just to display the value of an expression.
    package var inspectedDescription: String {
        var inspector = ValueInspector()
        return inspector.render(self)
    }
}

private struct ValueInspector {
    private var path = Set<ObjectIdentifier>()
    private let stackLimit = NativeStackLimit()

    mutating func render(_ value: JSValue) -> String {
        switch value {
        case .string(let text) where !path.isEmpty: return String(reflecting: text.text)
        case .bigInt(let number): return number.description + "n"
        case .number(let number) where number == 0 && number.sign == .minus: return "-0"
        case .object(let object):
            let id = ObjectIdentifier(object)
            guard stackLimit.hasSpace else { return "…" }
            guard path.insert(id).inserted else { return "[Circular]" }
            defer { path.remove(id) }
            return render(object)
        default: return value.description
        }
    }

    private mutating func render(_ object: JSObject) -> String {
        if let proxy = object.proxy {
            guard let target = proxy.target, let handler = proxy.handler else { return "Proxy { <revoked> }" }
            return "Proxy { target: \(render(.object(target))), handler: \(render(.object(handler))) }"
        }
        if let pattern = object.regExp {
            return "/\(JSInterpreter.escapedSource(pattern.source))/\(pattern.program.flags.text)"
        }
        if let time = object.dateValue { return time.isFinite ? JSTime.isoString(time).text : "Invalid Date" }
        if let promise = object.promise {
            switch promise.state {
            case .pending: return "Promise { <pending> }"
            case .fulfilled: return "Promise { \(render(promise.result)) }"
            case .rejected: return "Promise { <rejected> \(render(promise.result)) }"
            }
        }
        if let collection = object.collection {
            return "\(collection.isSet ? "Set" : "Map")(\(collection.count))"
        }
        if let primitive = object.primitive { return render(primitive) }
        if object.kind == .error {
            let name = object.dataString("name") ?? object.prototype?.dataString("name") ?? "Error"
            guard let message = object.dataString("message"), !message.isEmpty else { return name }
            return "\(name): \(message)"
        }
        if object.isCallable {
            guard let name = object.dataString("name"), !name.isEmpty else { return "[Function]" }
            return "[Function: \(name)]"
        }

        var fields: [String] = []
        if object.kind == .array {
            // Sparse arrays can cover the entire array-index range. Show each run
            // of holes once, and visit only the slots the array actually stores.
            for value in object.elements.buffer { fields.append(render(value)) }
            var next = object.elements.count
            func appendHoles(before index: Int) {
                let count = index - next
                if count > 0 { fields.append(count == 1 ? "<empty>" : "<\(count) empty>") }
            }
            var indexes: [Int] = []
            object.forEachStored { key, _ in
                if case .string(let name) = key, let index = JSObject.arrayIndex(name) {
                    indexes.append(index)
                }
            }
            for index in indexes.sorted() {
                appendHoles(before: index)
                if let property = object.ownProperty(String(index)) { fields.append(render(property.slot)) }
                next = index + 1
            }
            appendHoles(before: object.arrayLength)
            return "[" + fields.joined(separator: ", ") + "]"
        }
        for key in object.ownKeys() {
            guard let property = object.ownProperty(key), property.enumerable else { continue }
            fields.append(String(reflecting: key) + ": " + render(property.slot))
        }
        return "{" + fields.joined(separator: ", ") + "}"
    }

    private mutating func render(_ slot: JSProperty.Slot) -> String {
        switch slot {
        case .data(let value): render(value)
        case .accessor(let getter, _): getter == nil ? "[Setter]" : "[Getter]"
        case .host: "[Host accessor]"
        }
    }
}

extension JSObject {
    func dataString(_ name: String) -> String? {
        guard case .data(.string(let text)) = storedProperty(.string(name))?.slot else { return nil }
        return text.text
    }
}
