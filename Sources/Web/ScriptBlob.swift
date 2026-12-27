import Foundation
import JavaScript

/// File API byte snapshots shared by the Window and Worker bindings.
final class ScriptBlob: JSImmutableClone {
    let bytes: Data
    let type: String
    private let file: FileInfo?
    var name: String? { file?.name }
    var fileLastModified: Double? { file?.lastModified }

    static func restored(bytes: Data, type: String, name: String?, lastModified: Double?) -> ScriptBlob {
        if let name {
            return ScriptBlob(bytes: bytes, type: type, name: name, lastModified: lastModified)
        }
        return ScriptBlob(bytes: bytes, type: type)
    }

    struct Prototypes {
        let blob: JSObject
        let file: JSObject
        let formData: JSObject
    }

    var structuredCloneByteCount: Int {
        bytes.count + type.utf8.count + (file.map { $0.name.utf8.count + MemoryLayout<Double>.size } ?? 0)
    }

    private struct FileInfo: Sendable {
        let name: String
        let lastModified: Double

        static func require(_ receiver: JSValue) throws -> Self {
            guard let file = try ScriptBlob.require(receiver).file else {
                throw JSError.type("Expected a File")
            }
            return file
        }

        // Web IDL long long truncates and wraps modulo 2^64.
        static func milliseconds(_ value: Double) -> Double {
            guard value.isFinite else { return 0 }
            let residue = value.rounded(.towardZero).truncatingRemainder(dividingBy: 0x1p64)
            if residue >= 0x1p63 { return residue - 0x1p64 }
            if residue < -0x1p63 { return residue + 0x1p64 }
            return residue == 0 ? 0 : residue
        }
    }

    /// Convert the Web IDL union while iterating. A later part or an options
    /// getter can still change or detach a buffer before its bytes are copied.
    enum Part {
        case text(String)
        case buffer(JSValue)
        case blob(ScriptBlob)

        init(_ value: JSValue, in context: JSContext) throws {
            if case .object(let object) = value {
                if let blob = object.resolvingView.hostState as? ScriptBlob {
                    self = .blob(blob)
                    return
                }
                do {
                    try context.validateBufferSource(value, operation: "BlobPart")
                    self = .buffer(value)
                    return
                } catch JSError.type {}
            }
            self = .text(try context.string(value))
        }

        func snapshot(in context: JSContext, nativeEndings: Bool = false) throws -> Data {
            switch self {
            case .blob(let blob): return blob.bytes
            case .buffer(let value):
                return Data(
                    try context.bufferSourceBytes(value, operation: "BlobPart", detachedAsEmpty: true)
                )
            case .text(let text):
                guard nativeEndings else { return Data(text.utf8) }
                let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                return Data(normalized.utf8)
            }
        }
    }

    private init(bytes: Data, type: String, file: FileInfo? = nil) {
        self.file = file
        self.bytes = bytes
        self.type = type
    }

    convenience init(bytes: Data, type: String, name: String, lastModified: Double? = nil) {
        let time = lastModified ?? (Date().timeIntervalSince1970 * 1000).rounded(.down)
        self.init(bytes: bytes, type: type, file: FileInfo(name: name, lastModified: time))
    }

    func asFile(named filename: String?) -> ScriptBlob {
        if file != nil && filename == nil { return self }
        return ScriptBlob(
            bytes: bytes,
            type: type,
            name: filename ?? "blob",
            lastModified: file?.lastModified
        )
    }

    private static func normalizedType(_ type: String) -> String {
        type.utf8.allSatisfy { (0x20...0x7E).contains($0) } ? type.lowercased() : ""
    }

    // Fetch supplies an already serialized MIME type. Its parameter values are case-sensitive.
    static func value(bytes: Data, type: String, prototype: JSObject, in context: JSContext) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = ScriptBlob(bytes: bytes, type: type)
        return .object(object)
    }

    private convenience init(_ args: [JSValue], isFile: Bool = false, in context: JSContext) throws {
        guard !isFile || args.count >= 2 else { throw JSError.type("File requires parts and a name") }
        var parts: [Part] = []
        switch args.first ?? .undefined {
        case .undefined where !isFile: break
        case let input:
            let iterable = try context.forEachIterable(input) { parts.append(try Part($0, in: context)) }
            guard iterable else { throw JSError.type("Expected an iterable of Blob parts") }
        }
        let name = isFile ? try context.string(args[1]) : nil
        var lastModified: Double?
        var nativeEndings = false
        var type = ""
        let options = args.dropFirst(isFile ? 2 : 1).first ?? .undefined
        switch options {
        case .undefined, .null: break
        case .object:
            switch try context.property("endings", of: options) {
            case .undefined: break
            case let value:
                switch try context.string(value) {
                case "native": nativeEndings = true
                case "transparent": break
                default: throw JSError.type("Invalid Blob endings")
                }
            }
            switch try context.property("type", of: options) {
            case .undefined: break
            case let value: type = try context.string(value)
            }
            // Inherited dictionary members are converted before FilePropertyBag's own member.
            if isFile {
                switch try context.property("lastModified", of: options) {
                case .undefined: break
                case let value: lastModified = FileInfo.milliseconds(try context.number(value))
                }
            }
        default: throw JSError.type("Invalid Blob options")
        }
        var bytes = Data()
        for part in parts {
            try context.hostIterationStep()
            bytes.append(try part.snapshot(in: context, nativeEndings: nativeEndings))
        }
        if let name {
            self.init(bytes: bytes, type: Self.normalizedType(type), name: name, lastModified: lastModified)
        } else {
            self.init(bytes: bytes, type: Self.normalizedType(type))
        }
    }

    static func require(_ receiver: JSValue) throws -> ScriptBlob {
        guard case .object(let object) = receiver, let blob = object.resolvingView.hostState as? ScriptBlob
        else {
            throw JSError.type("Expected a Blob")
        }
        return blob
    }

    private func slice(_ args: [JSValue], in context: JSContext) throws -> ScriptBlob {
        func offset(_ index: Int, default fallback: Int) throws -> Int {
            guard args.indices.contains(index) else { return fallback }
            if case .undefined = args[index] { return fallback }
            // Web IDL [Clamp] rounds ties to even. Clipping to the byte range
            // before the integer conversion also handles infinities.
            let value = try context.number(args[index]).rounded(.toNearestOrEven)
            if value.isNaN || value <= -Double(bytes.count) { return 0 }
            if value >= Double(bytes.count) { return bytes.count }
            return value < 0 ? bytes.count + Int(value) : Int(value)
        }
        let start = try offset(0, default: 0)
        let end = try offset(1, default: bytes.count)
        let type: String
        switch args.dropFirst(2).first ?? .undefined {
        case .undefined: type = ""
        case let value: type = try context.string(value)
        }
        return ScriptBlob(bytes: bytes.subdata(in: start..<max(start, end)), type: Self.normalizedType(type))
    }

    @discardableResult
    static func install(in context: JSContext, streams: ScriptStreams.Readable) -> Prototypes {
        install(in: context) { streams }
    }

    @discardableResult
    static func install(in context: JSContext, streams: @escaping () -> ScriptStreams.Readable) -> Prototypes
    {
        let interface = context.installHostInterface("Blob", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            object.hostState = try ScriptBlob(args, in: context)
        }
        interface.getter("size") { .number(Double(try require($0).bytes.count)) }
        interface.getter("type") { .string(try require($0).type) }
        let prototype = interface.prototype
        let file = context.installHostInterface("File", length: 2, inheriting: prototype) {
            [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            object.hostState = try ScriptBlob(args, isFile: true, in: context)
        }
        file.getter("name") { .string(try FileInfo.require($0).name) }
        file.getter("lastModified") { .number(try FileInfo.require($0).lastModified) }
        let filePrototype = file.prototype
        context.registerClonePrototype(for: ScriptBlob.self) { $0.file == nil ? prototype : filePrototype }

        interface.method("slice", length: 0) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            let blob = try require(receiver).slice(args, in: context)
            let object = context.makeHostObject(prototype: prototype)
            object.hostState = blob
            return .object(object)
        }
        ScriptBodyInit.installReaders(on: interface, in: context) { receiver, complete in
            try complete(.success(require(receiver).bytes), nil)
        }
        interface.method("stream", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            return try streams().buffered(require(receiver).bytes, in: context).0
        }
        interface.method("textStream", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let text = ScriptBodyInit.decodeText(try require(receiver).bytes)
            return try streams().buffered(chunk: text.isEmpty ? nil : .string(text), in: context).0
        }
        let formData = ScriptFormData.install(in: context, filePrototype: file.prototype)
        ScriptFileList.install(in: context)
        return Prototypes(blob: prototype, file: file.prototype, formData: formData)
    }
}

/// W3C File API §5 FileList host interface.
final class ScriptFileList: JSReferenceHolder {
    private static let prototypeSlot = JSHostSlot("fileListPrototype")
    private var files: [JSObject]
    private let refresh: (() -> [JSObject]?)?

    init(_ files: [JSObject] = [], refresh: (() -> [JSObject]?)? = nil) {
        self.files = files
        self.refresh = refresh
    }

    private func currentFiles() -> [JSObject] {
        if let updated = refresh?() { files = updated }
        return files
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        files.claimStorage()
        for file in files { graph.visit(.object(file)) }
    }

    @discardableResult
    static func install(in context: JSContext) -> JSObject {
        if case .object(let existing) = prototypeSlot[context.globalObject] {
            return existing
        }
        let prototype = context.installHostInterface("FileList") { interface in
            interface.getter("length") { receiver in
                .number(Double(try require(receiver).currentFiles().count))
            }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let list = try require(receiver)
                guard let context, let arg = arguments.first else {
                    throw JSError.type("Missing index")
                }
                let index = UInt32(bitPattern: try context.int32(arg))
                let position = Int(index)
                let current = list.currentFiles()
                return current.indices.contains(position) ? .object(current[position]) : .null
            }
        }
        context.installArrayLikeIterator(on: prototype)
        prototypeSlot[context.globalObject] = .object(prototype)
        return prototype
    }

    static func make(
        _ files: [JSObject] = [],
        in context: JSContext,
        refresh: (() -> [JSObject]?)? = nil
    ) -> JSObject {
        let prototype = install(in: context)
        let list = ScriptFileList(files, refresh: refresh)
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = list
        object.defineLiveProperties(
            indexed: true,
            keys: { [weak list] in
                guard let list else { return [] }
                return list.currentFiles().indices.map(String.init)
            },
            value: { [weak list] key in
                guard let list, let index = JSObject.arrayIndex(key) else { return nil }
                let current = list.currentFiles()
                guard current.indices.contains(index) else { return nil }
                return .object(current[index])
            }
        )
        return object
    }

    static func require(_ receiver: JSValue) throws -> ScriptFileList {
        guard case .object(let object) = receiver, let list = object.hostState as? ScriptFileList else {
            throw JSError.type("Expected a FileList")
        }
        return list
    }
}
