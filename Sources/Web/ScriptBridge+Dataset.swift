import DOM
import JavaScript

extension ScriptBridge {
    func installDataset(on interface: JSHostInterface, namespace: NodeNamespace) {
        let cache = JSHostSlot("dataset")
        interface.getter("dataset") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try wrappedElement(from: receiver)
            guard node.namespace == namespace, case .object(let object) = receiver else {
                throw JSError.type("Invalid dataset receiver")
            }
            if let existing = cache[object] { return existing }
            let dataset = context.makeHostObject(prototype: datasetPrototype)
            dataset.defineNamedProperties(
                keys: {
                    node.attributeList.entries.compactMap {
                        $0.name.namespace == nil ? datasetKey($0.name.localName) : nil
                    }
                },
                value: { key in
                    guard let name = dataAttribute(key) else { return nil }
                    return node.attributeList[name].map(JSValue.string)
                },
                set: { [weak self] key, value in
                    guard let self else { return }
                    let text = try context.string(value)
                    guard let name = dataAttribute(key) else {
                        throw JSHostException("SyntaxError", "Invalid dataset key")
                    }
                    guard node.setAttribute(name, value: text) else {
                        throw JSHostException("InvalidCharacterError", "Invalid attribute name")
                    }
                    attributeDidChange(name, on: node)
                },
                remove: { [weak self] key in
                    if let name = dataAttribute(key), node.removeAttribute(name) {
                        self?.attributeDidChange(name, on: node)
                    }
                }
            )
            cache[object] = .object(dataset)
            return .object(dataset)
        }
    }
}

// HTML § Custom data attributes. Only ASCII letters participate in case conversion.
private func datasetKey(_ name: String) -> String? {
    guard name.utf8.starts(with: "data-".utf8) else { return nil }
    var result: [UInt8] = []
    for byte in name.utf8.dropFirst(5) {
        if (65...90).contains(byte) { return nil }
        if result.last == 45, (97...122).contains(byte) {
            result.removeLast()
            result.append(byte - 32)
        } else {
            result.append(byte)
        }
    }
    return String(decoding: result, as: UTF8.self)
}

private func dataAttribute(_ key: String) -> String? {
    var result = Array("data-".utf8)
    var afterHyphen = false
    for byte in key.utf8 {
        if afterHyphen, (97...122).contains(byte) { return nil }
        if (65...90).contains(byte) {
            result.append(45)
            result.append(byte + 32)
        } else {
            result.append(byte)
        }
        afterHyphen = byte == 45
    }
    return String(decoding: result, as: UTF8.self)
}
