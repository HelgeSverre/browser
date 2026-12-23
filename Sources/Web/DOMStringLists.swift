import JavaScript

/// Installs HTML's DOMStringList and creates lists that read their strings on each access.
final class DOMStringLists {
    private final class State {
        let strings: () -> [String]
        init(_ strings: @escaping () -> [String]) { self.strings = strings }

        static func from(_ receiver: JSValue) throws -> State {
            guard case .object(let object) = receiver, let state = object.hostState as? State else {
                throw JSError.type("Expected a DOMStringList")
            }
            return state
        }
    }

    private let prototype: JSObject

    init(_ context: JSContext) {
        prototype = context.installHostInterface("DOMStringList") { interface in
            interface.getter("length") { .number(Double(try State.from($0).strings().count)) }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let list = try State.from(receiver)
                guard let context else { return .undefined }
                guard let argument = arguments.first else {
                    throw JSError.type("DOMStringList.item requires an index")
                }
                let index = Int(UInt32(bitPattern: try context.int32(argument)))
                let strings = list.strings()
                return strings.indices.contains(index) ? .string(strings[index]) : .null
            }
            interface.method("contains", length: 1) { [weak context] receiver, arguments in
                let list = try State.from(receiver)
                guard let context else { return .undefined }
                guard let argument = arguments.first else {
                    throw JSError.type("DOMStringList.contains requires a string argument")
                }
                let needle = try context.string(argument).utf16
                return .boolean(list.strings().contains { $0.utf16.elementsEqual(needle) })
            }
        }
        context.installArrayLikeIterator(on: prototype)
    }

    func make(_ strings: @escaping () -> [String], in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = State(strings)
        object.defineLiveProperties(
            indexed: true,
            keys: { strings().indices.map(String.init) },
            value: { key in
                guard let index = JSObject.arrayIndex(key) else { return nil }
                let strings = strings()
                return strings.indices.contains(index) ? .string(strings[index]) : nil
            }
        )
        return object
    }
}
