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
        console.append(.log, .input, source)
        do {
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
    private var objects: [Handle: JSObject] = [:]

    func expand(_ handle: Handle) -> [Property]? {
        guard let object = objects[handle] else { return nil }
        return properties(of: object, limit: .max)
    }

    private func properties(of object: JSObject, limit: Int) -> [Property] {
        object.inspectProperties(limit: limit).map { name, value in
            let nested =
                value.map { describe($0, inline: false) }
                ?? Preview(kind: .accessor, text: "[Accessor]", handle: nil, properties: [])
            return Property(name: name, value: nested)
        }
    }

    func describe(_ value: JSValue, inline: Bool = true) -> Preview {
        let (kind, text) = Self.label(value)
        guard case .object(let object) = value, kind != .proxy else {
            return Preview(kind: kind, text: text, handle: nil, properties: [])
        }
        // Each expansion is one level. A self-reference can be opened on
        // demand without recursively walking it or re-opening its parent.
        let handle = Handle()
        objects[handle] = object
        return Preview(
            kind: kind,
            text: text,
            handle: handle,
            properties: inline ? properties(of: object, limit: 5) : []
        )
    }

    static func label(_ value: JSValue) -> (Preview.Kind, String) {
        switch value.inspection {
        case .undefined: return (.undefined, "undefined")
        case .null: return (.null, "null")
        case .boolean(let flag): return (.boolean, flag ? "true" : "false")
        case .number(let text): return (.number, text)
        case .bigInt(let text): return (.bigint, text)
        case .string(let text): return (.string, text)
        case .symbol(let name): return (.symbol, "Symbol(\(name))")
        case .function(let name): return (.function, "ƒ \(name)()")
        case .array(let length): return (.array, "Array(\(length))")
        case .proxy: return (.proxy, "Proxy")
        case .error(let name, let message):
            guard let message, !message.isEmpty else { return (.error, name) }
            return (.error, "\(name): \(message)")
        case .object(let name):
            if case .object(let object) = value, let node = object.hostState as? Node, node.isElement {
                var text = "<" + node.tag
                for (key, value) in node.attributes {
                    text += " \(key)=\"\(value)\""
                }
                return (.element, text + ">")
            }
            return (.object, name)
        }
    }
}
