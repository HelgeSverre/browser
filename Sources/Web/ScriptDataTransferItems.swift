import DOM
import Foundation
import JavaScript

/// HTML §6.11.3.1 `DataTransferItem` host binding.
final class ScriptDataTransferItem {
    private static let prototypeSlot = JSHostSlot("dataTransferItemPrototype")
    let store: DataTransfer
    let itemID: Int

    init(store: DataTransfer, itemID: Int) {
        self.store = store
        self.itemID = itemID
    }

    @discardableResult
    static func install(in context: JSContext, staged: Bool = false) -> JSObject {
        if case .object(let existing) = prototypeSlot[context.globalObject] {
            return existing
        }
        let configure: (JSHostInterface) -> Void = { interface in
            interface.getter("kind") { receiver in
                let item = try require(receiver)
                guard let entry = item.store.entry(forItemID: item.itemID) else { return .string("") }
                switch entry {
                case .string: return .string("string")
                case .file: return .string("file")
                }
            }
            interface.getter("type") { receiver in
                let item = try require(receiver)
                guard let entry = item.store.entry(forItemID: item.itemID) else { return .string("") }
                switch entry {
                case .string(let type, _): return .string(type)
                case .file(let file): return .string(file.type)
                }
            }
            interface.method("getAsString", length: 1) { [weak context] receiver, arguments in
                let item = try require(receiver)
                guard let context else { throw JSError.host("DataTransferItem realm closed") }
                guard let arg = arguments.first else {
                    throw JSError.type("DataTransferItem.getAsString requires 1 argument")
                }
                switch arg {
                case .null, .undefined:
                    return .undefined
                default:
                    let callback = try context.callback(from: arg)
                    if case .string(_, let value) = item.store.entry(forItemID: item.itemID) {
                        try context.enqueueMicrotask(callback, arguments: [.string(value)])
                    }
                    return .undefined
                }
            }
            interface.method("getAsFile", length: 0) { [weak context] receiver, _ in
                let item = try require(receiver)
                guard let context else { throw JSError.host("DataTransferItem realm closed") }
                guard case .file(let file) = item.store.entry(forItemID: item.itemID) else {
                    return .null
                }
                return .object(try ScriptDataTransfer.makeFile(file, in: context))
            }
        }
        let prototype =
            staged
            ? context.makeLazyHostInterface("DataTransferItem", configure: configure)
            : context.installHostInterface("DataTransferItem", configure: configure)
        prototypeSlot[context.globalObject] = .object(prototype)
        return prototype
    }

    static func installedPrototype(in context: JSContext) -> JSObject? {
        if case .object(let existing) = prototypeSlot[context.globalObject] { return existing }
        return nil
    }

    static func make(store: DataTransfer, itemID: Int, in context: JSContext) -> JSObject {
        let prototype = install(in: context)
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = ScriptDataTransferItem(store: store, itemID: itemID)
        return object
    }

    static func require(_ receiver: JSValue) throws -> ScriptDataTransferItem {
        guard case .object(let object) = receiver,
            let item = object.hostState as? ScriptDataTransferItem
        else {
            throw JSError.type("Expected a DataTransferItem")
        }
        return item
    }
}

/// HTML §6.11.3.1 `DataTransferItemList` live host binding.
final class ScriptDataTransferItemList {
    private static let prototypeSlot = JSHostSlot("dataTransferItemListPrototype")
    let store: DataTransfer
    private let wrappers = NSMapTable<NSNumber, JSObject>(
        keyOptions: [.strongMemory],
        valueOptions: [.weakMemory]
    )

    init(store: DataTransfer) {
        self.store = store
    }

    private func itemWrapper(forID itemID: Int, in context: JSContext) -> JSObject {
        let key = NSNumber(value: itemID)
        if let cached = wrappers.object(forKey: key) { return cached }
        let wrapper = ScriptDataTransferItem.make(store: store, itemID: itemID, in: context)
        wrappers.setObject(wrapper, forKey: key)
        return wrapper
    }

    @discardableResult
    static func install(in context: JSContext, staged: Bool = false) -> JSObject {
        if case .object(let existing) = prototypeSlot[context.globalObject] {
            return existing
        }
        let configure: (JSHostInterface) -> Void = { interface in
            interface.getter("length") { receiver in
                .number(Double(try require(receiver).store.itemCount))
            }
            interface.method("add", length: 1) { [weak context] receiver, arguments in
                let list = try require(receiver)
                guard let context else { throw JSError.host("DataTransferItemList realm closed") }
                guard !arguments.isEmpty else {
                    throw JSError.type("DataTransferItemList.add requires at least 1 argument")
                }
                if arguments.count == 1 {
                    guard case .object(let object) = arguments[0],
                        let blob = object.resolvingView.hostState as? ScriptBlob,
                        let name = blob.name
                    else {
                        throw JSError.type("Expected a File")
                    }
                    let file = DataTransfer.FileItem(name: name, type: blob.type, data: blob.bytes)
                    guard let index = list.store.addFile(file),
                        let itemID = list.store.itemID(at: index)
                    else {
                        return .null
                    }
                    return .object(list.itemWrapper(forID: itemID, in: context))
                }
                let data = try context.string(arguments[0])
                let type = try context.string(arguments[1])
                guard list.store.mode == .readWrite else { return .null }
                guard list.store.addString(data, type: type) else {
                    throw JSHostException(
                        "NotSupportedError",
                        "An item with type '\(type.lowercased())' already exists"
                    )
                }
                guard let itemID = list.store.itemID(at: list.store.itemCount - 1) else {
                    return .null
                }
                return .object(list.itemWrapper(forID: itemID, in: context))
            }
            interface.method("remove", length: 1) { [weak context] receiver, arguments in
                let list = try require(receiver)
                guard let context, let arg = arguments.first else {
                    throw JSError.type("Missing index")
                }
                let index = Int(UInt32(bitPattern: try context.int32(arg)))
                guard list.store.removeItem(at: index) else {
                    throw JSHostException("InvalidStateError", "DataTransferItemList is not writable")
                }
                return .undefined
            }
            interface.method("clear", length: 0) { receiver, _ in
                try require(receiver).store.clearItems()
                return .undefined
            }
        }
        let prototype =
            staged
            ? context.makeLazyHostInterface("DataTransferItemList", configure: configure)
            : context.installHostInterface("DataTransferItemList", configure: configure)
        context.installArrayLikeIterator(on: prototype)
        prototypeSlot[context.globalObject] = .object(prototype)
        return prototype
    }

    static func installedPrototype(in context: JSContext) -> JSObject? {
        if case .object(let existing) = prototypeSlot[context.globalObject] { return existing }
        return nil
    }

    static func make(store: DataTransfer, in context: JSContext) -> JSObject {
        let prototype = install(in: context)
        let list = ScriptDataTransferItemList(store: store)
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = list
        object.defineLiveProperties(
            indexed: true,
            keys: { [weak list] in
                guard let list else { return [] }
                return (0..<list.store.itemCount).map(String.init)
            },
            value: { [weak list, weak context] key in
                guard let list, let context,
                    let index = JSObject.arrayIndex(key),
                    let itemID = list.store.itemID(at: index)
                else { return nil }
                return .object(list.itemWrapper(forID: itemID, in: context))
            }
        )
        return object
    }

    static func require(_ receiver: JSValue) throws -> ScriptDataTransferItemList {
        guard case .object(let object) = receiver,
            let list = object.hostState as? ScriptDataTransferItemList
        else {
            throw JSError.type("Expected a DataTransferItemList")
        }
        return list
    }
}
