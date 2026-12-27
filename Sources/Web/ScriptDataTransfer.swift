import DOM
import JavaScript

enum ScriptDataTransfer {
    private static let dropEffects: Set<String> = ["none", "copy", "link", "move"]
    private static let allowedEffects: Set<String> = [
        "none", "copy", "copyLink", "copyMove", "link", "linkMove", "move", "all", "uninitialized",
    ]

    static func nullable(_ value: JSValue) throws -> JSValue {
        switch value {
        case .undefined, .null: return .null
        case .object(let object) where object.hostState is DataTransfer: return value
        default: throw JSError.type("Expected a DataTransfer")
        }
    }

    static func filePrototype(in context: JSContext) -> JSObject? {
        if let bridge = context.hostObjectCache as? ScriptBridge,
            let proto = bridge.fetches.bodyPrototypes?.file
        {
            return proto
        }
        if case .object(let ctor)? = context.globalObject["File"],
            case .object(let proto)? = ctor["prototype"]
        {
            return proto
        }
        return nil
    }

    static func makeFile(_ file: DataTransfer.FileItem, in context: JSContext) throws -> JSObject {
        let object: JSObject
        if let prototype = filePrototype(in: context) {
            object = context.makeHostObject(prototype: prototype)
        } else {
            object = try context.makeObject()
        }
        object.hostState = ScriptBlob(bytes: file.data, type: file.type, name: file.name)
        return object
    }

    static func install(in context: JSContext, staged: Bool = false) -> JSObject {
        ScriptDataTransferItem.install(in: context, staged: staged)
        ScriptDataTransferItemList.install(in: context, staged: staged)
        let initTransfer: (JSObject, [JSValue]) throws -> Void = { object, _ in
            object.hostState = DataTransfer()
        }
        let interface =
            staged
            ? context.makeLazyHostInterface("DataTransfer", length: 0, initialize: initTransfer)
            : context.installHostInterface("DataTransfer", length: 0, initialize: initTransfer)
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
        let items = JSHostSlot("items")
        interface.accessor(
            "dropEffect",
            get: { receiver in
                let (_, store) = try require(receiver)
                return .string(store.dropEffect)
            },
            set: { [weak context] receiver, value in
                let (_, store) = try require(receiver)
                guard let context else { throw JSError.host("DataTransfer realm closed") }
                let string = try context.string(value)
                if dropEffects.contains(string) { store.dropEffect = string }
            }
        )
        interface.accessor(
            "effectAllowed",
            get: { receiver in
                let (_, store) = try require(receiver)
                return .string(store.effectAllowed)
            },
            set: { [weak context] receiver, value in
                let (_, store) = try require(receiver)
                guard let context else { throw JSError.host("DataTransfer realm closed") }
                let string = try context.string(value)
                if allowedEffects.contains(string) { store.effectAllowed = string }
            }
        )
        interface.getter("items") { [weak context] receiver in
            let (object, store) = try require(receiver)
            if let cached = items[object] { return cached }
            guard let context else { throw JSError.host("DataTransfer realm closed") }
            let list = JSValue.object(ScriptDataTransferItemList.make(store: store, in: context))
            items[object] = list
            return list
        }
        interface.getter("files") { [weak context] receiver in
            let (object, store) = try require(receiver)
            if let cached = files[object] { return cached }
            guard let context else { throw JSError.host("DataTransfer realm closed") }
            var syncedRevision = store.revision
            let initial = try store.files.map { try makeFile($0, in: context) }
            let listObject = ScriptFileList.make(initial, in: context) { [weak context] in
                guard store.revision != syncedRevision, let context else { return nil }
                syncedRevision = store.revision
                return (try? store.files.map { try makeFile($0, in: context) }) ?? []
            }
            let list = JSValue.object(listObject)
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
        interface.method("setDragImage", length: 3) { [weak context] receiver, arguments in
            _ = try require(receiver)
            guard let context, arguments.count >= 3 else {
                throw JSError.type("DataTransfer.setDragImage requires 3 arguments")
            }
            guard case .object(let image) = arguments[0], let node = image.hostState as? Node,
                node.isElement
            else {
                throw JSError.type("DataTransfer.setDragImage requires an Element")
            }
            _ = try context.int32(arguments[1])
            _ = try context.int32(arguments[2])
            return .undefined
        }
        return interface.prototype
    }
}
