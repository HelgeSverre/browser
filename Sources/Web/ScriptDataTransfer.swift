import DOM
import JavaScript

enum ScriptDataTransfer {
    static func nullable(_ value: JSValue) throws -> JSValue {
        switch value {
        case .undefined, .null: return .null
        case .object(let object) where object.hostState is DataTransfer: return value
        default: throw JSError.type("Expected a DataTransfer")
        }
    }

    static func install(in context: JSContext) -> JSObject {
        let interface = context.installHostInterface("DataTransfer", length: 0) { object, _ in
            object.hostState = DataTransfer()
        }
        let freeze = Result {
            let object = context.globalObject["Object"] ?? .undefined
            return try context.callback(from: context.property("freeze", of: object))
        }

        func require(_ receiver: JSValue) throws -> (JSObject, DataTransfer) {
            guard case .object(let object) = receiver, let store = object.hostState as? DataTransfer else {
                throw JSError.type("Expected a DataTransfer")
            }
            return (object, store)
        }

        let types = JSHostSlot("types")
        let revision = JSHostSlot("revision")
        let files = JSHostSlot("files")
        interface.getter("files") { [weak context] receiver in
            let (object, _) = try require(receiver)
            if let cached = files[object] { return cached }
            guard let context else { throw JSError.host("DataTransfer realm closed") }
            let list = JSValue.object(ScriptFileList.make([], in: context))
            files[object] = list
            return list
        }
        interface.getter("types") { [weak context] receiver in
            let (object, store) = try require(receiver)
            if case .number(let version) = revision[object], version == Double(store.revision),
                let cached = types[object]
            {
                return cached
            }
            guard let context else { throw JSError.host("DataTransfer realm closed") }
            let array = try context.makeArray(store.types.map(JSValue.string))
            let frozen = try context.invoke(freeze.get(), arguments: [array])
            types[object] = frozen
            revision[object] = .number(Double(store.revision))
            return frozen
        }
        interface.method("getData", length: 1) { [weak context] receiver, arguments in
            let (_, store) = try require(receiver)
            guard let context, let format = arguments.first else { throw JSError.type("Missing format") }
            return .string(try store.data(for: context.string(format)) ?? "")
        }
        interface.method("setData", length: 2) { [weak context] receiver, arguments in
            let (_, store) = try require(receiver)
            guard let context, arguments.count >= 2 else { throw JSError.type("Expected a format and data") }
            let format = try context.string(arguments[0])
            let value = try context.string(arguments[1])
            store.setData(value, for: format)
            return .undefined
        }
        interface.method("clearData", length: 0) { [weak context] receiver, arguments in
            let (_, store) = try require(receiver)
            guard let context else { throw JSError.host("DataTransfer realm closed") }
            switch arguments.first {
            case nil, .undefined: store.clearData(nil)
            case .some(let format): try store.clearData(context.string(format))
            }
            return .undefined
        }
        return interface.prototype
    }
}
