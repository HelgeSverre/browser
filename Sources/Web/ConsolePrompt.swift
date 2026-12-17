import DOM
import Foundation
import JavaScript

extension PageConsole {
    package typealias Completion = JSContext.Completion

    package struct Handle: Hashable, Sendable {
        fileprivate let id = UUID()
    }

    package struct Preview: Equatable, Sendable {
        package enum Kind: Sendable, Equatable {
            case undefined, null, boolean, number, bigint, string, symbol, function, array, object, element,
                error, proxy, accessor
        }

        package let kind: Kind
        package let text: String
        package let handle: Handle?
        package let properties: [Property]
    }

    package struct Property: Equatable, Sendable {
        package let name: String
        package let value: Preview
    }
}

extension Page {
    package func expandConsole(_ handle: PageConsole.Handle) -> [PageConsole.Property]? {
        scripts?.prompt.expand(handle)
    }

    package func completeConsole(_ expression: String, in console: PageConsole) -> [PageConsole.Completion] {
        guard let bridge = try? consoleBridge(for: console) else { return [] }
        return bridge.context.completions(for: expression)
    }
}

extension ScriptBridge {
    func evaluatePrompt(_ source: String, in console: PageConsole) {
        console.append(.log, .input, jsDisplayText(source))
        do {
            guard source.utf8.count <= 65536 else { throw JSError.budgetExceeded("source too long") }
            let result = try context.evaluateForInspection(source)
            let preview = prompt.describe(result.value)
            console.append(result.thrown ? .error : .log, .result, preview.text, preview: preview)
        } catch {
            let text = Task.isCancelled ? "Canceled" : PageDiagnostic.RuntimeFailure(error).rawValue
            let preview = PageConsole.Preview(kind: .error, text: text, handle: nil, properties: [])
            console.append(.error, .result, text, preview: preview)
        }
    }
}

/// Only the document's script bridge retains live values. Snapshots and
/// observers receive opaque handles which cannot reopen a discarded realm.
final class ConsolePrompt {
    typealias Preview = PageConsole.Preview
    typealias Property = PageConsole.Property
    typealias Handle = PageConsole.Handle
    private var objects: [(handle: Handle, object: JSObject, depth: Int)] = []
    private var next = 0

    func expand(_ handle: Handle) -> [Property]? {
        guard let value = objects.first(where: { $0.handle == handle }) else { return nil }
        return properties(of: value.object, depth: value.depth, limit: 64)
    }

    private func retain(_ object: JSObject, depth: Int) -> Handle? {
        guard depth < 8 else { return nil }
        let handle = Handle()
        if objects.count < 256 {
            objects.append((handle, object, depth))
        } else {
            objects[next] = (handle, object, depth)
            next = (next + 1) % objects.count
        }
        return handle
    }

    private func properties(of object: JSObject, depth: Int, limit: Int) -> [Property] {
        object.inspectProperties(limit: limit).map { name, value in
            let nested =
                value.map { describe($0, depth: depth + 1) }
                ?? Preview(kind: .accessor, text: "[Accessor]", handle: nil, properties: [])
            return Property(name: jsDisplayText(name, limit: 128), value: nested)
        }
    }

    func describe(_ value: JSValue, depth: Int = 0) -> Preview {
        let (kind, text) = Self.label(value)
        guard case .object(let object) = value, kind != .proxy else {
            return Preview(kind: kind, text: text, handle: nil, properties: [])
        }
        return Preview(
            kind: kind,
            text: text,
            handle: retain(object, depth: depth),
            properties: depth == 0 ? properties(of: object, depth: depth, limit: 5) : []
        )
    }

    static func label(_ value: JSValue) -> (Preview.Kind, String) {
        switch value.inspection {
        case .undefined: return (.undefined, "undefined")
        case .null: return (.null, "null")
        case .boolean(let flag): return (.boolean, flag ? "true" : "false")
        case .number(let text): return (.number, text)
        case .bigInt(let text): return (.bigint, jsDisplayText(text, limit: 512))
        case .string(let text): return (.string, jsDisplayText(text, limit: 512))
        case .symbol(let name): return (.symbol, "Symbol(\(jsDisplayText(name, limit: 128)))")
        case .function(let name): return (.function, "ƒ \(jsDisplayText(name, limit: 128))()")
        case .array(let length): return (.array, "Array(\(length))")
        case .proxy: return (.proxy, "Proxy")
        case .error(let name, let message):
            guard let message, !message.isEmpty else { return (.error, name) }
            return (.error, "\(name): \(jsDisplayText(message, limit: 512))")
        case .object(let name):
            if case .object(let object) = value, let node = object.hostState as? Node, node.isElement {
                var text = "<" + jsDisplayText(node.tag, limit: 64)
                for (key, value) in node.attributes.prefix(3) {
                    text += " \(jsDisplayText(key, limit: 32))=\"\(jsDisplayText(value, limit: 64))\""
                }
                return (.element, text + ">")
            }
            return (.object, jsDisplayText(name, limit: 128))
        }
    }
}
