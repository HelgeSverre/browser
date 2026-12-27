import Foundation
import Graphics
import JavaScript

/// Installs `WebGLRenderingContext`, `WebGL2RenderingContext`, and all WebGL object interfaces.
final class WebGLBindings {
    private static let constants1Schema = JSLazyPropertySchema(WebGLConstants.webgl1.map { JSString($0.0) })
    private static let constants2Schema = JSLazyPropertySchema(WebGLConstants.webgl2.map { JSString($0.0) })

    let types: WebGLTypePrototypes
    let context1Prototype: JSObject
    let context2Prototype: JSObject

    init(_ realm: CanvasRealm) {
        types = WebGLTypePrototypes(in: realm.context)
        context1Prototype = realm.context.installHostInterface("WebGLRenderingContext") { api in
            api.lazyConstants(schema: Self.constants1Schema) { .number(WebGLConstants.webgl1[$0].1) }
            Self.installCommonProperties(on: api, realm: realm)
            Self.installStateAndCapabilities(on: api, realm: realm, isWebGL2Interface: false)
            Self.installBufferMethods(on: api, realm: realm, isWebGL2Interface: false)
            Self.installShaderAndProgramMethods(on: api, realm: realm)
            Self.installUniformMethods(on: api, realm: realm, isWebGL2Interface: false)
            Self.installVertexAttribMethods(on: api, realm: realm, isWebGL2Interface: false)
            Self.installTextureMethods(on: api, realm: realm, isWebGL2Interface: false)
            Self.installFramebufferMethods(on: api, realm: realm, isWebGL2Interface: false)
            Self.installDrawAndClearMethods(on: api, realm: realm, isWebGL2Interface: false)
        }
        context2Prototype = realm.context.installHostInterface("WebGL2RenderingContext") { api in
            api.lazyConstants(schema: Self.constants2Schema) { .number(WebGLConstants.webgl2[$0].1) }
            Self.installCommonProperties(on: api, realm: realm)
            Self.installStateAndCapabilities(on: api, realm: realm, isWebGL2Interface: true)
            Self.installBufferMethods(on: api, realm: realm, isWebGL2Interface: true)
            Self.installShaderAndProgramMethods(on: api, realm: realm)
            Self.installUniformMethods(on: api, realm: realm, isWebGL2Interface: true)
            Self.installVertexAttribMethods(on: api, realm: realm, isWebGL2Interface: true)
            Self.installTextureMethods(on: api, realm: realm, isWebGL2Interface: true)
            Self.installFramebufferMethods(on: api, realm: realm, isWebGL2Interface: true)
            Self.installDrawAndClearMethods(on: api, realm: realm, isWebGL2Interface: true)
            Self.installWebGL2OnlyMethods(on: api, realm: realm)
        }
    }

    static func parseAttributes(_ value: JSValue?, in context: JSContext) throws -> WebGLAttributes {
        var attrs = WebGLAttributes()
        guard let value else { return attrs }
        switch value {
        case .undefined, .null:
            return attrs
        case .object:
            break
        default:
            return attrs
        }

        func boolOption(_ key: String, default fallback: Bool) throws -> Bool {
            let prop = try context.property(key, of: value)
            if case .undefined = prop { return fallback }
            return prop.isTruthy
        }

        attrs.alpha = try boolOption("alpha", default: attrs.alpha)
        attrs.depth = try boolOption("depth", default: attrs.depth)
        attrs.stencil = try boolOption("stencil", default: attrs.stencil)
        attrs.antialias = try boolOption("antialias", default: attrs.antialias)
        attrs.premultipliedAlpha = try boolOption("premultipliedAlpha", default: attrs.premultipliedAlpha)
        attrs.preserveDrawingBuffer = try boolOption(
            "preserveDrawingBuffer",
            default: attrs.preserveDrawingBuffer
        )
        attrs.failIfMajorPerformanceCaveat = try boolOption(
            "failIfMajorPerformanceCaveat",
            default: attrs.failIfMajorPerformanceCaveat
        )
        attrs.desynchronized = try boolOption("desynchronized", default: attrs.desynchronized)
        let pref = try context.property("powerPreference", of: value)
        if case .undefined = pref {
            // keep default
        } else {
            let text = try context.string(pref)
            if text == "default" || text == "high-performance" || text == "low-power" {
                attrs.powerPreference = text
            }
        }
        return attrs
    }

    // MARK: - Argument Parsing & TypedArray Helpers

    private static func uint32Arg(_ args: [JSValue], _ index: Int, in js: JSContext) throws -> UInt32 {
        guard index < args.count else { return 0 }
        return UInt32(bitPattern: try js.int32(args[index]))
    }

    private static func int32Arg(_ args: [JSValue], _ index: Int, in js: JSContext) throws -> Int32 {
        guard index < args.count else { return 0 }
        return try js.int32(args[index])
    }

    private static func floatArg(_ args: [JSValue], _ index: Int, in js: JSContext) throws -> Float {
        guard index < args.count else { return 0 }
        return Float(try js.number(args[index]))
    }

    private static func intOffsetArg(_ args: [JSValue], _ index: Int, in js: JSContext) throws -> Int {
        guard index < args.count else { return 0 }
        let num = try js.number(args[index])
        if !num.isFinite { return 0 }
        return Int(num.rounded(.towardZero))
    }

    private static func uint64Arg(_ args: [JSValue], _ index: Int, in js: JSContext) throws -> UInt64 {
        guard index < args.count else { return 0 }
        let num = try js.number(args[index])
        if !num.isFinite || num < 0 { return 0 }
        if num >= Double(UInt64.max) { return UInt64.max }
        return UInt64(num.rounded(.towardZero))
    }

    private static func makeInt32Array(_ values: [Int32], in js: JSContext) throws -> JSValue {
        let bytes = values.withUnsafeBytes { Array($0) }
        return try js.makeBufferView(
            .typedArray(.int32),
            bytes: bytes,
            byteOffset: 0,
            byteLength: bytes.count
        )
    }

    private static func makeUint32Array(_ values: [UInt32], in js: JSContext) throws -> JSValue {
        let bytes = values.withUnsafeBytes { Array($0) }
        return try js.makeBufferView(
            .typedArray(.uint32),
            bytes: bytes,
            byteOffset: 0,
            byteLength: bytes.count
        )
    }

    private static func makeFloat32Array(_ values: [Float], in js: JSContext) throws -> JSValue {
        let bytes = values.withUnsafeBytes { Array($0) }
        return try js.makeBufferView(
            .typedArray(.float32),
            bytes: bytes,
            byteOffset: 0,
            byteLength: bytes.count
        )
    }

    private static func withTypedSequence<T>(
        _ rawBytes: [UInt8],
        as type: T.Type,
        offset: Int,
        length: Int,
        gl: WebGLContext,
        _ body: (UnsafeBufferPointer<T>) -> Void
    ) -> Bool {
        rawBytes.withUnsafeBytes { raw in
            let stride = MemoryLayout<T>.stride
            let totalCount = raw.count / stride
            guard offset >= 0, length >= 0, offset <= totalCount else {
                gl.recordError(WebGLConstants.invalidValue)
                return false
            }
            let remaining = totalCount - offset
            let count: Int
            if length > 0 {
                guard length <= remaining else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return false
                }
                count = length
            } else {
                count = remaining
            }
            guard count > 0, let base = raw.baseAddress else {
                body(UnsafeBufferPointer<T>(start: nil, count: 0))
                return true
            }
            let byteStart = offset * stride
            let byteEnd = byteStart + count * stride
            let slice = UnsafeRawBufferPointer(rebasing: raw[byteStart..<byteEnd])
            if Int(bitPattern: slice.baseAddress) & (MemoryLayout<T>.alignment - 1) == 0 {
                slice.withMemoryRebound(to: T.self) { body($0) }
            } else {
                let aligned = UnsafeMutableBufferPointer<T>.allocate(capacity: count)
                defer { aligned.deallocate() }
                if let dst = aligned.baseAddress {
                    memcpy(dst, base.advanced(by: byteStart), count * stride)
                }
                body(UnsafeBufferPointer(aligned))
            }
            return true
        }
    }

    private static func withSequenceSlice<T>(
        _ items: [T],
        offset: Int,
        length: Int,
        gl: WebGLContext,
        _ body: (UnsafeBufferPointer<T>) -> Void
    ) -> Bool {
        guard offset >= 0, length >= 0, offset <= items.count else {
            gl.recordError(WebGLConstants.invalidValue)
            return false
        }
        let remaining = items.count - offset
        let count: Int
        if length > 0 {
            guard length <= remaining else {
                gl.recordError(WebGLConstants.invalidValue)
                return false
            }
            count = length
        } else {
            count = remaining
        }
        let end = offset + count
        items.withUnsafeBufferPointer { buf in
            body(UnsafeBufferPointer(rebasing: buf[offset..<end]))
        }
        return true
    }

    @discardableResult
    private static func withFloatSequence(
        _ value: JSValue,
        srcOffset: Int,
        srcLength: Int,
        in js: JSContext,
        gl: WebGLContext,
        _ body: (UnsafeBufferPointer<Float>) -> Void
    ) throws -> Bool {
        // NOTE: JSBufferView currently only exposes copiedBytes() (source is fileprivate in JavaScript),
        // so this eliminates the secondary [Float] and slice copies; a future JSBufferView.withUnsafeBytes
        // API can remove the remaining single byte copy.
        if value.typedArrayKind == .float32, let view = try? js.bufferView(value) {
            let raw = try view.copiedBytes()
            return withTypedSequence(raw, as: Float.self, offset: srcOffset, length: srcLength, gl: gl, body)
        }
        var all: [Float] = []
        let ok = try js.forEachIterable(value) { item in
            all.append(Float(try js.number(item)))
        }
        guard ok else { throw JSError.type("Expected Float32Array or sequence of numbers") }
        return withSequenceSlice(all, offset: srcOffset, length: srcLength, gl: gl, body)
    }

    @discardableResult
    private static func withInt32Sequence(
        _ value: JSValue,
        srcOffset: Int,
        srcLength: Int,
        in js: JSContext,
        gl: WebGLContext,
        _ body: (UnsafeBufferPointer<Int32>) -> Void
    ) throws -> Bool {
        if value.typedArrayKind == .int32, let view = try? js.bufferView(value) {
            let raw = try view.copiedBytes()
            return withTypedSequence(raw, as: Int32.self, offset: srcOffset, length: srcLength, gl: gl, body)
        }
        var all: [Int32] = []
        let ok = try js.forEachIterable(value) { item in
            all.append(try js.int32(item))
        }
        guard ok else { throw JSError.type("Expected Int32Array or sequence of integers") }
        return withSequenceSlice(all, offset: srcOffset, length: srcLength, gl: gl, body)
    }

    @discardableResult
    private static func withUint32Sequence(
        _ value: JSValue,
        srcOffset: Int,
        srcLength: Int,
        in js: JSContext,
        gl: WebGLContext,
        _ body: (UnsafeBufferPointer<UInt32>) -> Void
    ) throws -> Bool {
        if value.typedArrayKind == .uint32, let view = try? js.bufferView(value) {
            let raw = try view.copiedBytes()
            return withTypedSequence(
                raw,
                as: UInt32.self,
                offset: srcOffset,
                length: srcLength,
                gl: gl,
                body
            )
        }
        var all: [UInt32] = []
        let ok = try js.forEachIterable(value) { item in
            all.append(UInt32(bitPattern: try js.int32(item)))
        }
        guard ok else { throw JSError.type("Expected Uint32Array or sequence of unsigned integers") }
        return withSequenceSlice(all, offset: srcOffset, length: srcLength, gl: gl, body)
    }

    private static func withBufferSourceSlice(
        _ value: JSValue,
        srcOffset: Int,
        length: Int,
        in js: JSContext,
        gl: WebGLContext,
        _ body: (UnsafeRawBufferPointer) -> Void
    ) throws {
        if let view = try? js.bufferView(value) {
            let bytes = try view.copiedBytes()
            let elemSize = view.elementSize
            guard srcOffset >= 0, length >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            let (byteStart, startOverflow) = srcOffset.multipliedReportingOverflow(by: elemSize)
            guard !startOverflow, byteStart <= bytes.count else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            let remaining = bytes.count - byteStart
            let byteCount: Int
            if length > 0 {
                let (requested, lenOverflow) = length.multipliedReportingOverflow(by: elemSize)
                guard !lenOverflow, requested <= remaining else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return
                }
                byteCount = requested
            } else {
                byteCount = remaining
            }
            bytes.withUnsafeBytes { raw in
                body(UnsafeRawBufferPointer(rebasing: raw[byteStart..<(byteStart + byteCount)]))
            }
            return
        }
        let bytes = try js.bufferSourceBytes(value, operation: "WebGL buffer operation")
        guard srcOffset == 0 && length == 0 else {
            gl.recordError(WebGLConstants.invalidValue)
            return
        }
        bytes.withUnsafeBytes(body)
    }

    // MARK: - Object Extraction Helpers

    private static func requireBuffer(_ value: JSValue?, gl: WebGLContext) -> WebGLBufferState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLBufferState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireProgram(_ value: JSValue?, gl: WebGLContext) -> WebGLProgramState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLProgramState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireShader(_ value: JSValue?, gl: WebGLContext) -> WebGLShaderState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLShaderState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireTexture(_ value: JSValue?, gl: WebGLContext) -> WebGLTextureState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLTextureState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireFramebuffer(_ value: JSValue?, gl: WebGLContext) -> WebGLFramebufferState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLFramebufferState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireRenderbuffer(_ value: JSValue?, gl: WebGLContext) -> WebGLRenderbufferState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLRenderbufferState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireSampler(_ value: JSValue?, gl: WebGLContext) -> WebGLSamplerState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLSamplerState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireQuery(_ value: JSValue?, gl: WebGLContext) -> WebGLQueryState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLQueryState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireSync(_ value: JSValue?, gl: WebGLContext) -> WebGLSyncState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLSyncState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func requireTransformFeedback(
        _ value: JSValue?,
        gl: WebGLContext
    ) -> WebGLTransformFeedbackState? {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLTransformFeedbackState,
            state.context === gl
        else { return nil }
        return state
    }

    private static func resolveUniformLocation(_ value: JSValue?, gl: WebGLContext) -> Int32? {
        guard let value else { return nil }
        switch value {
        case .null, .undefined:
            return nil
        case .object(let obj):
            guard let loc = obj.hostState as? WebGLUniformLocationState else {
                gl.recordError(WebGLConstants.invalidOperation)
                return nil
            }
            guard let activeProg = gl.currentProgram?.hostState as? WebGLProgramState,
                loc.isValid(for: activeProg)
            else {
                gl.recordError(WebGLConstants.invalidOperation)
                return nil
            }
            return loc.location
        default:
            gl.recordError(WebGLConstants.invalidOperation)
            return nil
        }
    }

    // MARK: - Common Properties

    private static func installCommonProperties(on api: JSHostInterface, realm: CanvasRealm) {
        api.getter("canvas") { try WebGLContext.from($0).surface.object }
        api.getter("drawingBufferWidth") { receiver in
            .number(Double(try WebGLContext.from(receiver).drawingBufferWidth))
        }
        api.getter("drawingBufferHeight") { receiver in
            .number(Double(try WebGLContext.from(receiver).drawingBufferHeight))
        }
        api.accessor(
            "drawingBufferColorSpace",
            get: { receiver in
                _ = try WebGLContext.from(receiver)
                return .string("srgb")
            },
            set: { [weak realm] receiver, value in
                _ = try WebGLContext.from(receiver)
                _ = try realm?.context.string(value)
            }
        )
        api.accessor(
            "unpackColorSpace",
            get: { receiver in
                _ = try WebGLContext.from(receiver)
                return .string("srgb")
            },
            set: { [weak realm] receiver, value in
                _ = try WebGLContext.from(receiver)
                _ = try realm?.context.string(value)
            }
        )
    }

    // MARK: - State, Capabilities, Extensions & Pipeline

    private static func installStateAndCapabilities(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("getContextAttributes", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let obj = try realm.context.makeObject()
            let a = gl.attributes
            obj["alpha"] = .boolean(a.alpha)
            obj["depth"] = .boolean(a.depth)
            obj["stencil"] = .boolean(a.stencil)
            obj["antialias"] = .boolean(a.antialias && gl.backend.sampleCount > 1)
            obj["premultipliedAlpha"] = .boolean(a.premultipliedAlpha)
            obj["preserveDrawingBuffer"] = .boolean(a.preserveDrawingBuffer)
            obj["failIfMajorPerformanceCaveat"] = .boolean(a.failIfMajorPerformanceCaveat)
            obj["desynchronized"] = .boolean(a.desynchronized)
            obj["powerPreference"] = .string(a.powerPreference)
            obj["xrCompatible"] = .boolean(false)
            return .object(obj)
        }

        api.method("isContextLost", length: 0) { receiver, _ in
            .boolean(try WebGLContext.from(receiver).isContextLost)
        }

        api.method("getSupportedExtensions", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let list = gl.extensions.supportedExtensions(
                isWebGL2: gl.isWebGL2,
                glExtensions: gl.backend.getSupportedGLExtensions()
            )
            return try realm.context.makeArray(list.map(JSValue.string))
        }

        api.method("getExtension", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .null }
            let name = try realm.context.string(first)
            guard let ext = try gl.extensions.extensionObject(named: name, for: gl, realm: realm) else {
                return .null
            }
            return .object(ext)
        }

        api.method("getError", length: 0) { receiver, _ in
            .number(Double(try WebGLContext.from(receiver).popError()))
        }

        api.method("getShaderPrecisionFormat", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let shaderType = try Self.uint32Arg(args, 0, in: realm.context)
            let precisionType = try Self.uint32Arg(args, 1, in: realm.context)
            guard
                shaderType == WebGLConstants.vertexShader || shaderType == WebGLConstants.fragmentShader
            else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            let validPrecisions: Set<UInt32> = [
                WebGLConstants.lowFloat, WebGLConstants.mediumFloat, WebGLConstants.highFloat,
                WebGLConstants.lowInt, WebGLConstants.mediumInt, WebGLConstants.highInt,
            ]
            guard validPrecisions.contains(precisionType) else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            let fmt = gl.backend.getShaderPrecisionFormat(
                shaderType: shaderType,
                precisionType: precisionType
            )
            let obj = realm.context.makeHostObject(
                prototype: realm.webgl.types.shaderPrecisionFormat
            )
            obj.hostState = WebGLShaderPrecisionFormatState(fmt)
            return .object(obj)
        }

        api.method("getParameter", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, !args.isEmpty else { return .null }
            let pname = try Self.uint32Arg(args, 0, in: realm.context)
            return try Self.handleGetParameter(pname, gl: gl, realm: realm, isWebGL2: isWebGL2Interface)
        }

        api.method("flush", length: 0) { receiver, _ in
            let gl = try WebGLContext.from(receiver)
            if !gl.isContextLost { gl.backend.flush() }
            return .undefined
        }

        api.method("finish", length: 0) { receiver, _ in
            let gl = try WebGLContext.from(receiver)
            if !gl.isContextLost { gl.backend.finish() }
            return .undefined
        }

        api.method("hint", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let mode = try Self.uint32Arg(args, 1, in: realm.context)
            gl.backend.hint(target: target, mode: mode)
            return .undefined
        }

        api.method("pixelStorei", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let pname = try Self.uint32Arg(args, 0, in: realm.context)
            let param: Int32
            if args.count >= 2, case .boolean(let b) = args[1] {
                param = b ? 1 : 0
            } else {
                param = try Self.int32Arg(args, 1, in: realm.context)
            }
            if let err = gl.pixelStore.set(
                pname: pname,
                param: param,
                isWebGL2: gl.isWebGL2,
                backend: gl.backend
            ) {
                gl.recordError(err)
            }
            return .undefined
        }

        api.method("viewport", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let x = try Self.int32Arg(args, 0, in: realm.context)
            let y = try Self.int32Arg(args, 1, in: realm.context)
            let w = try Self.int32Arg(args, 2, in: realm.context)
            let h = try Self.int32Arg(args, 3, in: realm.context)
            guard w >= 0, h >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.viewport(x: x, y: y, width: w, height: h)
            return .undefined
        }

        api.method("scissor", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let x = try Self.int32Arg(args, 0, in: realm.context)
            let y = try Self.int32Arg(args, 1, in: realm.context)
            let w = try Self.int32Arg(args, 2, in: realm.context)
            let h = try Self.int32Arg(args, 3, in: realm.context)
            guard w >= 0, h >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.scissor(x: x, y: y, width: w, height: h)
            return .undefined
        }

        api.method("enable", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.enable(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("disable", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.disable(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("isEnabled", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .boolean(false) }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .boolean(false) }
            return .boolean(gl.backend.isEnabled(try Self.uint32Arg(args, 0, in: realm.context)))
        }

        api.method("blendColor", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.blendColor(
                red: try Self.floatArg(args, 0, in: realm.context),
                green: try Self.floatArg(args, 1, in: realm.context),
                blue: try Self.floatArg(args, 2, in: realm.context),
                alpha: try Self.floatArg(args, 3, in: realm.context)
            )
            return .undefined
        }

        api.method("blendEquation", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let mode = try Self.uint32Arg(args, 0, in: realm.context)
            if !gl.isWebGL2,
                mode == WebGLConstants.min || mode == WebGLConstants.max,
                !gl.extensions.isEnabled("EXT_blend_minmax")
            {
                gl.recordError(WebGLConstants.invalidEnum)
                return .undefined
            }
            gl.backend.blendEquation(mode)
            return .undefined
        }

        api.method("blendEquationSeparate", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let modeRGB = try Self.uint32Arg(args, 0, in: realm.context)
            let modeAlpha = try Self.uint32Arg(args, 1, in: realm.context)
            if !gl.isWebGL2,
                modeRGB == WebGLConstants.min || modeRGB == WebGLConstants.max
                    || modeAlpha == WebGLConstants.min || modeAlpha == WebGLConstants.max,
                !gl.extensions.isEnabled("EXT_blend_minmax")
            {
                gl.recordError(WebGLConstants.invalidEnum)
                return .undefined
            }
            gl.backend.blendEquationSeparate(modeRGB: modeRGB, modeAlpha: modeAlpha)
            return .undefined
        }

        api.method("blendFunc", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.blendFunc(
                sfactor: try Self.uint32Arg(args, 0, in: realm.context),
                dfactor: try Self.uint32Arg(args, 1, in: realm.context)
            )
            return .undefined
        }

        api.method("blendFuncSeparate", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.blendFuncSeparate(
                srcRGB: try Self.uint32Arg(args, 0, in: realm.context),
                dstRGB: try Self.uint32Arg(args, 1, in: realm.context),
                srcAlpha: try Self.uint32Arg(args, 2, in: realm.context),
                dstAlpha: try Self.uint32Arg(args, 3, in: realm.context)
            )
            return .undefined
        }

        api.method("colorMask", length: 4) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.colorMask(
                red: args.count > 0 ? args[0].isTruthy : false,
                green: args.count > 1 ? args[1].isTruthy : false,
                blue: args.count > 2 ? args[2].isTruthy : false,
                alpha: args.count > 3 ? args[3].isTruthy : false
            )
            return .undefined
        }

        api.method("cullFace", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.cullFace(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("frontFace", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.frontFace(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("depthFunc", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.depthFunc(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("depthMask", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.depthMask(args.first?.isTruthy ?? false)
            return .undefined
        }

        api.method("depthRange", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let zNear = try Self.floatArg(args, 0, in: realm.context)
            let zFar = try Self.floatArg(args, 1, in: realm.context)
            guard zNear <= zFar else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            gl.backend.depthRange(near: min(1, max(0, zNear)), far: min(1, max(0, zFar)))
            return .undefined
        }

        api.method("stencilFunc", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.stencilFunc(
                try Self.uint32Arg(args, 0, in: realm.context),
                ref: try Self.int32Arg(args, 1, in: realm.context),
                mask: try Self.uint32Arg(args, 2, in: realm.context)
            )
            return .undefined
        }

        api.method("stencilFuncSeparate", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.stencilFuncSeparate(
                face: try Self.uint32Arg(args, 0, in: realm.context),
                fn: try Self.uint32Arg(args, 1, in: realm.context),
                ref: try Self.int32Arg(args, 2, in: realm.context),
                mask: try Self.uint32Arg(args, 3, in: realm.context)
            )
            return .undefined
        }

        api.method("stencilMask", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.stencilMask(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("stencilMaskSeparate", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.stencilMaskSeparate(
                face: try Self.uint32Arg(args, 0, in: realm.context),
                mask: try Self.uint32Arg(args, 1, in: realm.context)
            )
            return .undefined
        }

        api.method("stencilOp", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.stencilOp(
                fail: try Self.uint32Arg(args, 0, in: realm.context),
                zfail: try Self.uint32Arg(args, 1, in: realm.context),
                zpass: try Self.uint32Arg(args, 2, in: realm.context)
            )
            return .undefined
        }

        api.method("stencilOpSeparate", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.stencilOpSeparate(
                face: try Self.uint32Arg(args, 0, in: realm.context),
                fail: try Self.uint32Arg(args, 1, in: realm.context),
                zfail: try Self.uint32Arg(args, 2, in: realm.context),
                zpass: try Self.uint32Arg(args, 3, in: realm.context)
            )
            return .undefined
        }

        api.method("lineWidth", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let width = try Self.floatArg(args, 0, in: realm.context)
            guard width > 0 && width.isFinite else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.lineWidth(width)
            return .undefined
        }

        api.method("polygonOffset", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.polygonOffset(
                factor: try Self.floatArg(args, 0, in: realm.context),
                units: try Self.floatArg(args, 1, in: realm.context)
            )
            return .undefined
        }

        api.method("sampleCoverage", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let value = try Self.floatArg(args, 0, in: realm.context)
            let invert = args.count > 1 ? args[1].isTruthy : false
            gl.backend.sampleCoverage(value: min(1, max(0, value)), invert: invert)
            return .undefined
        }
    }

    private static func handleGetParameter(
        _ pname: UInt32,
        gl: WebGLContext,
        realm: CanvasRealm,
        isWebGL2: Bool
    ) throws -> JSValue {
        let js = realm.context
        let b = gl.backend

        switch pname {
        // Strings
        case WebGLConstants.version:
            return .string(gl.isWebGL2 ? "WebGL 2.0 (OpenGL ES 3.0)" : "WebGL 1.0 (OpenGL ES 2.0)")
        case WebGLConstants.shadingLanguageVersion:
            return .string(gl.isWebGL2 ? "WebGL GLSL ES 3.00" : "WebGL GLSL ES 1.00")
        case WebGLConstants.vendor:
            return .string("Browser")
        case WebGLConstants.renderer:
            return .string("WebGL")
        case WebGLConstants.unmaskedVendorWebGL:
            guard gl.extensions.isEnabled("WEBGL_debug_renderer_info") else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            return .string(b.getString(WebGLConstants.vendor) ?? "Browser")
        case WebGLConstants.unmaskedRendererWebGL:
            guard gl.extensions.isEnabled("WEBGL_debug_renderer_info") else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            return .string(b.getString(WebGLConstants.renderer) ?? "WebGL")

        // Pixel store parameters
        case WebGLConstants.unpackFlipYWebGL:
            return .boolean(gl.pixelStore.unpackFlipY)
        case WebGLConstants.unpackPremultiplyAlphaWebGL:
            return .boolean(gl.pixelStore.unpackPremultiplyAlpha)
        case WebGLConstants.unpackColorspaceConversionWebGL:
            return .number(Double(gl.pixelStore.unpackColorspaceConversion))
        case WebGLConstants.unpackAlignment:
            return .number(Double(gl.pixelStore.unpackAlignment))
        case WebGLConstants.packAlignment:
            return .number(Double(gl.pixelStore.packAlignment))
        case WebGLConstants.unpackRowLength where isWebGL2:
            return .number(Double(gl.pixelStore.unpackRowLength))
        case WebGLConstants.unpackSkipRows where isWebGL2:
            return .number(Double(gl.pixelStore.unpackSkipRows))
        case WebGLConstants.unpackSkipPixels where isWebGL2:
            return .number(Double(gl.pixelStore.unpackSkipPixels))
        case WebGLConstants.unpackImageHeight where isWebGL2:
            return .number(Double(gl.pixelStore.unpackImageHeight))
        case WebGLConstants.unpackSkipImages where isWebGL2:
            return .number(Double(gl.pixelStore.unpackSkipImages))
        case WebGLConstants.packRowLength where isWebGL2:
            return .number(Double(gl.pixelStore.packRowLength))
        case WebGLConstants.packSkipRows where isWebGL2:
            return .number(Double(gl.pixelStore.packSkipRows))
        case WebGLConstants.packSkipPixels where isWebGL2:
            return .number(Double(gl.pixelStore.packSkipPixels))

        // Object bindings
        case WebGLConstants.currentProgram:
            return gl.currentProgram.map(JSValue.object) ?? .null
        case WebGLConstants.framebufferBinding:
            return gl.boundDrawFramebuffer.map(JSValue.object) ?? .null
        case WebGLConstants.readFramebufferBinding where isWebGL2:
            return gl.boundReadFramebuffer.map(JSValue.object) ?? .null
        case WebGLConstants.renderbufferBinding:
            return gl.boundRenderbuffer.map(JSValue.object) ?? .null
        case WebGLConstants.arrayBufferBinding:
            return gl.boundBuffer(for: WebGLConstants.arrayBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.elementArrayBufferBinding:
            return gl.boundBuffer(for: WebGLConstants.elementArrayBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.uniformBufferBinding where isWebGL2:
            return gl.boundBuffer(for: WebGLConstants.uniformBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.copyReadBufferBinding where isWebGL2:
            return gl.boundBuffer(for: WebGLConstants.copyReadBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.copyWriteBufferBinding where isWebGL2:
            return gl.boundBuffer(for: WebGLConstants.copyWriteBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.pixelPackBufferBinding where isWebGL2:
            return gl.boundBuffer(for: WebGLConstants.pixelPackBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.pixelUnpackBufferBinding where isWebGL2:
            return gl.boundBuffer(for: WebGLConstants.pixelUnpackBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.transformFeedbackBufferBinding where isWebGL2:
            return gl.boundBuffer(for: WebGLConstants.transformFeedbackBuffer).map(JSValue.object) ?? .null
        case WebGLConstants.vertexArrayBinding:
            guard isWebGL2 || gl.extensions.isEnabled("OES_vertex_array_object") else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            return gl.boundVertexArray.map(JSValue.object) ?? .null
        case WebGLConstants.textureBinding2D:
            return gl.boundTexture(for: WebGLConstants.texture2D).map(JSValue.object) ?? .null
        case WebGLConstants.textureBindingCubeMap:
            return gl.boundTexture(for: WebGLConstants.textureCubeMap).map(JSValue.object) ?? .null
        case WebGLConstants.textureBinding3D where isWebGL2:
            return gl.boundTexture(for: WebGLConstants.texture3D).map(JSValue.object) ?? .null
        case WebGLConstants.textureBinding2DArray where isWebGL2:
            return gl.boundTexture(for: WebGLConstants.texture2DArray).map(JSValue.object) ?? .null
        case WebGLConstants.samplerBinding where isWebGL2:
            return gl.boundSamplers[gl.activeTextureUnit].map(JSValue.object) ?? .null
        case WebGLConstants.transformFeedbackBinding where isWebGL2:
            return gl.boundTransformFeedback.map(JSValue.object) ?? .null
        case WebGLConstants.activeTexture:
            return .number(Double(WebGLConstants.texture0 + gl.activeTextureUnit))

        // Booleans
        case WebGLConstants.blend, WebGLConstants.cullFace, WebGLConstants.depthTest,
            WebGLConstants.dither, WebGLConstants.polygonOffsetFill,
            WebGLConstants.sampleAlphaToCoverage, WebGLConstants.sampleCoverage,
            WebGLConstants.scissorTest, WebGLConstants.stencilTest,
            WebGLConstants.depthWritemask, WebGLConstants.sampleCoverageInvert:
            return .boolean(b.getBoolean(pname))
        case WebGLConstants.rasterizerDiscard where isWebGL2,
            WebGLConstants.transformFeedbackActive where isWebGL2,
            WebGLConstants.transformFeedbackPaused where isWebGL2:
            return .boolean(b.getBoolean(pname))
        case WebGLConstants.colorWritemask:
            let mask = b.getBooleans(pname, count: 4)
            return try js.makeArray(mask.map(JSValue.boolean))

        // Float32Array results
        case WebGLConstants.colorClearValue, WebGLConstants.blendColor:
            return try makeFloat32Array(b.getFloats(pname, count: 4), in: js)
        case WebGLConstants.depthRange:
            return try makeFloat32Array(b.getFloats(pname, count: 2), in: js)
        case WebGLConstants.aliasedLineWidthRange, WebGLConstants.aliasedPointSizeRange:
            var range = b.getFloats(pname, count: 2)
            if range.count == 2 && range[0] == 0 && range[1] == 0 {
                range = [1, 1]
            }
            return try makeFloat32Array(range, in: js)

        // Int32Array results
        case WebGLConstants.viewport, WebGLConstants.scissorBox:
            return try makeInt32Array(b.getIntegers(pname, count: 4), in: js)
        case WebGLConstants.maxViewportDims:
            return try makeInt32Array(b.getIntegers(pname, count: 2), in: js)

        // Uint32Array results
        case WebGLConstants.compressedTextureFormats:
            return try makeUint32Array([], in: js)

        // Scalar Floats
        case WebGLConstants.depthClearValue, WebGLConstants.lineWidth,
            WebGLConstants.polygonOffsetFactor, WebGLConstants.polygonOffsetUnits,
            WebGLConstants.sampleCoverageValue:
            return .number(Double(b.getFloat(pname)))
        case WebGLConstants.maxTextureLodBias where isWebGL2:
            return .number(Double(b.getFloat(pname)))
        case WebGLConstants.maxTextureMaxAnisotropyEXT:
            guard gl.extensions.isAnisotropicFilteringEnabled else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            return .number(Double(b.getFloat(pname)))

        // Computed ES / WebGL compatibility limits on OpenGL 4.1 Core
        case WebGLConstants.maxVertexUniformVectors:
            let comps = b.getInteger(WebGLConstants.maxVertexUniformComponents)
            return .number(Double(max(128, comps / 4)))
        case WebGLConstants.maxFragmentUniformVectors:
            let comps = b.getInteger(WebGLConstants.maxFragmentUniformComponents)
            return .number(Double(max(128, comps / 4)))
        case WebGLConstants.maxVaryingVectors:
            let comps = b.getInteger(WebGLConstants.maxVaryingComponents)
            return .number(Double(max(15, comps / 4)))
        case WebGLConstants.implementationColorReadFormat:
            return .number(Double(WebGLConstants.rgba))
        case WebGLConstants.implementationColorReadType:
            return .number(Double(WebGLConstants.unsignedByte))
        case WebGLConstants.maxElementIndex where isWebGL2:
            return .number(Double(UInt32.max))
        case WebGLConstants.maxServerWaitTimeout where isWebGL2:
            return .number(Double(b.getInteger64(pname)))
        case WebGLConstants.maxClientWaitTimeoutWebGL where isWebGL2:
            return .number(0)
        case WebGLConstants.maxUniformBlockSize where isWebGL2,
            WebGLConstants.maxCombinedVertexUniformComponents where isWebGL2,
            WebGLConstants.maxCombinedFragmentUniformComponents where isWebGL2:
            return .number(Double(b.getInteger64(pname)))
        case WebGLConstants.readBuffer where isWebGL2:
            let raw = UInt32(bitPattern: b.getInteger(pname))
            if gl.boundReadFramebufferHandle == 0 && raw == WebGLConstants.colorAttachment0 {
                return .number(Double(WebGLConstants.back))
            }
            return .number(Double(raw))
        case WebGLConstants.drawBuffer0...(WebGLConstants.drawBuffer0 + 15):
            guard isWebGL2 || gl.extensions.isEnabled("WEBGL_draw_buffers") else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            let raw = UInt32(bitPattern: b.getInteger(pname))
            if gl.isDefaultDrawFramebufferBound && pname == WebGLConstants.drawBuffer0
                && raw == WebGLConstants.colorAttachment0
            {
                return .number(Double(WebGLConstants.back))
            }
            return .number(Double(raw))
        case WebGLConstants.maxDrawBuffers, WebGLConstants.maxColorAttachments:
            guard isWebGL2 || gl.extensions.isEnabled("WEBGL_draw_buffers") else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            return .number(Double(b.getInteger(pname)))

        // Standard integer / enum queries
        case WebGLConstants.maxTextureSize, WebGLConstants.maxCubeMapTextureSize,
            WebGLConstants.maxRenderbufferSize, WebGLConstants.maxVertexAttribs,
            WebGLConstants.maxVertexTextureImageUnits, WebGLConstants.maxTextureImageUnits,
            WebGLConstants.maxCombinedTextureImageUnits, WebGLConstants.subpixelBits,
            WebGLConstants.redBits, WebGLConstants.greenBits, WebGLConstants.blueBits,
            WebGLConstants.alphaBits, WebGLConstants.depthBits, WebGLConstants.stencilBits,
            WebGLConstants.samples, WebGLConstants.sampleBuffers,
            WebGLConstants.blendDstRGB, WebGLConstants.blendSrcRGB,
            WebGLConstants.blendDstAlpha, WebGLConstants.blendSrcAlpha,
            WebGLConstants.blendEquationRGB, WebGLConstants.blendEquationAlpha,
            WebGLConstants.cullFaceMode, WebGLConstants.frontFace, WebGLConstants.depthFunc,
            WebGLConstants.stencilFunc, WebGLConstants.stencilFail,
            WebGLConstants.stencilPassDepthFail, WebGLConstants.stencilPassDepthPass,
            WebGLConstants.stencilRef, WebGLConstants.stencilValueMask, WebGLConstants.stencilWritemask,
            WebGLConstants.stencilBackFunc, WebGLConstants.stencilBackFail,
            WebGLConstants.stencilBackPassDepthFail, WebGLConstants.stencilBackPassDepthPass,
            WebGLConstants.stencilBackRef, WebGLConstants.stencilBackValueMask,
            WebGLConstants.stencilBackWritemask, WebGLConstants.stencilClearValue,
            WebGLConstants.generateMipmapHint:
            return .number(Double(b.getInteger(pname)))

        case WebGLConstants.fragmentShaderDerivativeHint:
            guard isWebGL2 || gl.extensions.isEnabled("OES_standard_derivatives") else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            return .number(Double(b.getInteger(pname)))

        case WebGLConstants.max3DTextureSize where isWebGL2,
            WebGLConstants.maxArrayTextureLayers where isWebGL2,
            WebGLConstants.maxSamples where isWebGL2,
            WebGLConstants.maxElementsIndices where isWebGL2,
            WebGLConstants.maxElementsVertices where isWebGL2,
            WebGLConstants.maxUniformBufferBindings where isWebGL2,
            WebGLConstants.maxVertexUniformBlocks where isWebGL2,
            WebGLConstants.maxFragmentUniformBlocks where isWebGL2,
            WebGLConstants.maxCombinedUniformBlocks where isWebGL2,
            WebGLConstants.uniformBufferOffsetAlignment where isWebGL2,
            WebGLConstants.maxVertexUniformComponents where isWebGL2,
            WebGLConstants.maxFragmentUniformComponents where isWebGL2,
            WebGLConstants.maxVaryingComponents where isWebGL2,
            WebGLConstants.maxVertexOutputComponents where isWebGL2,
            WebGLConstants.maxFragmentInputComponents where isWebGL2,
            WebGLConstants.minProgramTexelOffset where isWebGL2,
            WebGLConstants.maxProgramTexelOffset where isWebGL2,
            WebGLConstants.maxTransformFeedbackInterleavedComponents where isWebGL2,
            WebGLConstants.maxTransformFeedbackSeparateAttribs where isWebGL2,
            WebGLConstants.maxTransformFeedbackSeparateComponents where isWebGL2:
            return .number(Double(b.getInteger(pname)))

        default:
            gl.recordError(WebGLConstants.invalidEnum)
            return .null
        }
    }

    // MARK: - Buffers

    private static func installBufferMethods(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("createBuffer", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createBuffer()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.buffer)
            obj.hostState = WebGLBufferState(handle: handle, context: gl)
            return .object(obj)
        }

        api.method("deleteBuffer", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLBufferState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                for (target, bound) in gl.boundBuffers where bound === obj {
                    gl.boundBuffers.removeValue(forKey: target)
                }
                for (vao, bound) in gl.vaoElementArrayBuffers where bound === obj {
                    gl.vaoElementArrayBuffers.removeValue(forKey: vao)
                }
                gl.backend.deleteBuffer(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }

        api.method("isBuffer", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let state = Self.requireBuffer(args.first, gl: gl),
                !state.deleted, state.everBound
            else { return .boolean(false) }
            return .boolean(gl.backend.isBuffer(state.handle))
        }

        api.method("bindBuffer", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let bufferArg = args.count > 1 ? args[1] : .null
            switch bufferArg {
            case .null, .undefined:
                gl.setBoundBuffer(nil, for: target)
                gl.backend.bindBuffer(target, 0)
            case .object(let obj):
                guard let state = obj.hostState as? WebGLBufferState, state.context === gl, !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                gl.setBoundBuffer(obj, for: target)
                gl.backend.bindBuffer(target, state.handle)
            default:
                gl.recordError(WebGLConstants.invalidOperation)
            }
            return .undefined
        }

        api.method("bufferData", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let dataOrSize = args[1]
            let usage = try Self.uint32Arg(args, 2, in: realm.context)

            switch dataOrSize {
            case .null, .undefined:
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            case .object:
                let srcOffset =
                    (isWebGL2Interface && args.count >= 4)
                    ? try Self.intOffsetArg(args, 3, in: realm.context)
                    : 0
                let length =
                    (isWebGL2Interface && args.count >= 5)
                    ? try Self.intOffsetArg(args, 4, in: realm.context)
                    : 0
                try Self.withBufferSourceSlice(
                    dataOrSize,
                    srcOffset: srcOffset,
                    length: length,
                    in: realm.context,
                    gl: gl
                ) { raw in
                    gl.backend.bufferData(target, data: raw, usage: usage)
                }
            default:
                let size = try Self.intOffsetArg(args, 1, in: realm.context)
                guard size >= 0 else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return .undefined
                }
                gl.backend.bufferData(target, size: size, usage: usage)
            }
            return .undefined
        }

        api.method("bufferSubData", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let dstByteOffset = try Self.intOffsetArg(args, 1, in: realm.context)
            guard dstByteOffset >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let srcOffset =
                (isWebGL2Interface && args.count >= 4)
                ? try Self.intOffsetArg(args, 3, in: realm.context)
                : 0
            let length =
                (isWebGL2Interface && args.count >= 5)
                ? try Self.intOffsetArg(args, 4, in: realm.context)
                : 0
            try Self.withBufferSourceSlice(
                args[2],
                srcOffset: srcOffset,
                length: length,
                in: realm.context,
                gl: gl
            ) { raw in
                gl.backend.bufferSubData(target, offset: dstByteOffset, data: raw)
            }
            return .undefined
        }

        api.method("getBufferParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            return .number(Double(gl.backend.getBufferParameter(target, pname: pname)))
        }
    }

    // MARK: - Shaders & Programs

    private static func installShaderAndProgramMethods(on api: JSHostInterface, realm: CanvasRealm) {
        api.method("createShader", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let type = try Self.uint32Arg(args, 0, in: realm.context)
            guard type == WebGLConstants.vertexShader || type == WebGLConstants.fragmentShader else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
            let handle = gl.backend.createShader(type)
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.shader)
            obj.hostState = WebGLShaderState(handle: handle, type: type, context: gl)
            return .object(obj)
        }

        api.method("deleteShader", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            default:
                guard let state = Self.requireShader(first, gl: gl) else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                gl.backend.deleteShader(state.handle)
                return .undefined
            }
        }

        api.method("isShader", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let state = Self.requireShader(args.first, gl: gl), !state.deleted else {
                return .boolean(false)
            }
            return .boolean(gl.backend.isShader(state.handle))
        }

        api.method("shaderSource", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            guard let shader = Self.requireShader(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            shader.source = try realm.context.string(args[1])
            return .undefined
        }

        api.method("getShaderSource", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            guard let shader = Self.requireShader(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            return .string(shader.source)
        }

        api.method("compileShader", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            guard let shader = Self.requireShader(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            let stage: GLSLShaderStage = (shader.type == WebGLConstants.vertexShader) ? .vertex : .fragment
            do {
                let translated = try GLSLTranslator.translate(
                    shader.source,
                    stage: stage,
                    enabledExtensions: gl.extensions.glslEnabledExtensions
                )
                if translated.isES3 && !gl.isWebGL2 {
                    shader.translatedSource = nil
                    shader.translationError = "ERROR: GLSL ES 3.00 shaders require a WebGL 2.0 context"
                    shader.compiled = false
                    return .undefined
                }
                shader.translatedSource = translated.source
                shader.translationError = nil
                gl.backend.shaderSource(shader.handle, translated.source)
                gl.backend.compileShader(shader.handle)
                shader.compiled =
                    gl.backend.getShaderParameter(shader.handle, pname: WebGLConstants.compileStatus) != 0
            } catch {
                shader.translatedSource = nil
                shader.translationError = "ERROR: \(error)"
                shader.compiled = false
            }
            return .undefined
        }

        api.method("getShaderParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            guard let shader = Self.requireShader(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            switch pname {
            case WebGLConstants.deleteStatus:
                return .boolean(
                    shader.deleted || gl.backend.getShaderParameter(shader.handle, pname: pname) != 0
                )
            case WebGLConstants.compileStatus:
                if shader.translationError != nil { return .boolean(false) }
                return .boolean(gl.backend.getShaderParameter(shader.handle, pname: pname) != 0)
            case WebGLConstants.shaderType:
                return .number(Double(shader.type))
            case WebGLConstants.completionStatusKHR:
                guard gl.extensions.isEnabled("KHR_parallel_shader_compile") else {
                    gl.recordError(WebGLConstants.invalidEnum)
                    return .null
                }
                return .boolean(true)
            default:
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
        }

        api.method("getShaderInfoLog", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            guard let shader = Self.requireShader(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            if let err = shader.translationError { return .string(err) }
            return .string(gl.backend.getShaderInfoLog(shader.handle))
        }

        api.method("createProgram", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createProgram()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.program)
            obj.hostState = WebGLProgramState(handle: handle, context: gl)
            return .object(obj)
        }

        api.method("deleteProgram", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLProgramState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                gl.backend.deleteProgram(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }

        api.method("isProgram", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let state = Self.requireProgram(args.first, gl: gl), !state.deleted
            else { return .boolean(false) }
            return .boolean(gl.backend.isProgram(state.handle))
        }

        api.method("attachShader", length: 2) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            guard let program = Self.requireProgram(args[0], gl: gl),
                case .object(let shaderObj) = args[1],
                let shader = shaderObj.hostState as? WebGLShaderState,
                shader.context === gl
            else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            if !program.attachedShaders.contains(where: { $0 === shaderObj }) {
                program.attachedShaders.append(shaderObj)
            }
            gl.backend.attachShader(program.handle, shader.handle)
            return .undefined
        }

        api.method("detachShader", length: 2) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            guard let program = Self.requireProgram(args[0], gl: gl),
                case .object(let shaderObj) = args[1],
                let shader = shaderObj.hostState as? WebGLShaderState,
                shader.context === gl
            else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            program.attachedShaders.removeAll { $0 === shaderObj }
            gl.backend.detachShader(program.handle, shader.handle)
            return .undefined
        }

        api.method("getAttachedShaders", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            guard let program = Self.requireProgram(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            return try realm.context.makeArray(program.attachedShaders.map(JSValue.object))
        }

        api.method("linkProgram", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            guard let program = Self.requireProgram(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            program.linkGeneration &+= 1
            for shaderObj in program.attachedShaders {
                if let s = shaderObj.hostState as? WebGLShaderState, let err = s.translationError {
                    program.linkErrorLog = "Attached shader failed translation: \(err)"
                    return .undefined
                }
            }
            program.linkErrorLog = nil
            gl.backend.linkProgram(program.handle)
            return .undefined
        }

        api.method("validateProgram", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            guard let program = Self.requireProgram(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            gl.backend.validateProgram(program.handle)
            return .undefined
        }

        api.method("useProgram", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let arg = args.first ?? .null
            switch arg {
            case .null, .undefined:
                gl.currentProgram = nil
                gl.backend.useProgram(0)
            case .object(let obj):
                guard let state = obj.hostState as? WebGLProgramState, state.context === gl, !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                gl.currentProgram = obj
                gl.backend.useProgram(state.handle)
            default:
                gl.recordError(WebGLConstants.invalidOperation)
            }
            return .undefined
        }

        api.method("getProgramParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            guard let program = Self.requireProgram(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            switch pname {
            case WebGLConstants.deleteStatus:
                return .boolean(
                    program.deleted || gl.backend.getProgramParameter(program.handle, pname: pname) != 0
                )
            case WebGLConstants.linkStatus:
                if program.linkErrorLog != nil { return .boolean(false) }
                return .boolean(gl.backend.getProgramParameter(program.handle, pname: pname) != 0)
            case WebGLConstants.validateStatus:
                return .boolean(gl.backend.getProgramParameter(program.handle, pname: pname) != 0)
            case WebGLConstants.attachedShaders, WebGLConstants.activeAttributes,
                WebGLConstants.activeUniforms:
                return .number(Double(gl.backend.getProgramParameter(program.handle, pname: pname)))
            case WebGLConstants.activeUniformBlocks where gl.isWebGL2,
                WebGLConstants.transformFeedbackVaryings where gl.isWebGL2,
                WebGLConstants.transformFeedbackBufferMode where gl.isWebGL2:
                return .number(Double(gl.backend.getProgramParameter(program.handle, pname: pname)))
            case WebGLConstants.completionStatusKHR:
                guard gl.extensions.isEnabled("KHR_parallel_shader_compile") else {
                    gl.recordError(WebGLConstants.invalidEnum)
                    return .null
                }
                return .boolean(true)
            default:
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
        }

        api.method("getProgramInfoLog", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            guard let program = Self.requireProgram(args.first, gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            if let err = program.linkErrorLog { return .string(err) }
            return .string(gl.backend.getProgramInfoLog(program.handle))
        }

        api.method("bindAttribLocation", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            guard let program = Self.requireProgram(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            let name = try realm.context.string(args[2])
            if name.hasPrefix("gl_") {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            gl.backend.bindAttribLocation(program.handle, index: index, name: name)
            return .undefined
        }

        api.method("getAttribLocation", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .number(-1) }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .number(-1) }
            guard let program = Self.requireProgram(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .number(-1)
            }
            let name = try realm.context.string(args[1])
            return .number(Double(gl.backend.getAttribLocation(program.handle, name: name)))
        }

        api.method("getActiveAttrib", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            guard let program = Self.requireProgram(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            guard let info = gl.backend.getActiveAttrib(program.handle, index: index) else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.activeInfo)
            obj.hostState = WebGLActiveInfoState(info)
            return .object(obj)
        }

        api.method("getActiveUniform", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            guard let program = Self.requireProgram(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            guard let info = gl.backend.getActiveUniform(program.handle, index: index) else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.activeInfo)
            obj.hostState = WebGLActiveInfoState(info)
            return .object(obj)
        }

        api.method("getUniformLocation", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            guard let program = Self.requireProgram(args[0], gl: gl) else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            let name = try realm.context.string(args[1])
            let location = gl.backend.getUniformLocation(program.handle, name: name)
            guard location >= 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.uniformLocation)
            obj.hostState = WebGLUniformLocationState(location: location, program: program)
            return .object(obj)
        }

        api.method("getUniform", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            guard let program = Self.requireProgram(args[0], gl: gl),
                case .object(let locObj) = args[1],
                let loc = locObj.hostState as? WebGLUniformLocationState,
                loc.isValid(for: program)
            else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .null
            }
            return try Self.readUniformValue(
                program: program,
                location: loc.location,
                gl: gl,
                js: realm.context
            )
        }
    }

    private static func readUniformValue(
        program: WebGLProgramState,
        location: Int32,
        gl: WebGLContext,
        js: JSContext
    ) throws -> JSValue {
        let count = gl.backend.getProgramParameter(program.handle, pname: WebGLConstants.activeUniforms)
        var uniformType: UInt32 = WebGLConstants.float
        for i in 0..<max(0, count) {
            guard let info = gl.backend.getActiveUniform(program.handle, index: UInt32(i)) else { continue }
            let baseName = info.name.hasSuffix("[0]") ? String(info.name.dropLast(3)) : info.name
            if gl.backend.getUniformLocation(program.handle, name: info.name) == location {
                uniformType = info.type
                break
            }
            if info.size > 1 {
                for elem in 0..<info.size {
                    if gl.backend.getUniformLocation(program.handle, name: "\(baseName)[\(elem)]") == location
                    {
                        uniformType = info.type
                        break
                    }
                }
            }
        }

        switch uniformType {
        case WebGLConstants.float:
            return .number(
                Double(gl.backend.getUniformfv(program.handle, location: location, count: 1).first ?? 0)
            )
        case WebGLConstants.floatVec2:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 2),
                in: js
            )
        case WebGLConstants.floatVec3:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 3),
                in: js
            )
        case WebGLConstants.floatVec4:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 4),
                in: js
            )
        case WebGLConstants.floatMat2:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 4),
                in: js
            )
        case WebGLConstants.floatMat3:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 9),
                in: js
            )
        case WebGLConstants.floatMat4:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 16),
                in: js
            )
        case WebGLConstants.floatMat2x3, WebGLConstants.floatMat3x2:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 6),
                in: js
            )
        case WebGLConstants.floatMat2x4, WebGLConstants.floatMat4x2:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 8),
                in: js
            )
        case WebGLConstants.floatMat3x4, WebGLConstants.floatMat4x3:
            return try makeFloat32Array(
                gl.backend.getUniformfv(program.handle, location: location, count: 12),
                in: js
            )
        case WebGLConstants.bool:
            return .boolean(
                (gl.backend.getUniformiv(program.handle, location: location, count: 1).first ?? 0) != 0
            )
        case WebGLConstants.boolVec2:
            return try js.makeArray(
                gl.backend.getUniformiv(program.handle, location: location, count: 2).map {
                    .boolean($0 != 0)
                }
            )
        case WebGLConstants.boolVec3:
            return try js.makeArray(
                gl.backend.getUniformiv(program.handle, location: location, count: 3).map {
                    .boolean($0 != 0)
                }
            )
        case WebGLConstants.boolVec4:
            return try js.makeArray(
                gl.backend.getUniformiv(program.handle, location: location, count: 4).map {
                    .boolean($0 != 0)
                }
            )
        case WebGLConstants.int, WebGLConstants.sampler2D, WebGLConstants.samplerCube,
            WebGLConstants.sampler3D, WebGLConstants.sampler2DShadow, WebGLConstants.sampler2DArray,
            WebGLConstants.sampler2DArrayShadow, WebGLConstants.samplerCubeShadow,
            WebGLConstants.intSampler2D, WebGLConstants.intSampler3D, WebGLConstants.intSamplerCube,
            WebGLConstants.intSampler2DArray, WebGLConstants.unsignedIntSampler2D,
            WebGLConstants.unsignedIntSampler3D, WebGLConstants.unsignedIntSamplerCube,
            WebGLConstants.unsignedIntSampler2DArray:
            return .number(
                Double(gl.backend.getUniformiv(program.handle, location: location, count: 1).first ?? 0)
            )
        case WebGLConstants.intVec2:
            return try makeInt32Array(
                gl.backend.getUniformiv(program.handle, location: location, count: 2),
                in: js
            )
        case WebGLConstants.intVec3:
            return try makeInt32Array(
                gl.backend.getUniformiv(program.handle, location: location, count: 3),
                in: js
            )
        case WebGLConstants.intVec4:
            return try makeInt32Array(
                gl.backend.getUniformiv(program.handle, location: location, count: 4),
                in: js
            )
        case WebGLConstants.unsignedInt:
            return .number(
                Double(gl.backend.getUniformuiv(program.handle, location: location, count: 1).first ?? 0)
            )
        case WebGLConstants.unsignedIntVec2:
            return try makeUint32Array(
                gl.backend.getUniformuiv(program.handle, location: location, count: 2),
                in: js
            )
        case WebGLConstants.unsignedIntVec3:
            return try makeUint32Array(
                gl.backend.getUniformuiv(program.handle, location: location, count: 3),
                in: js
            )
        case WebGLConstants.unsignedIntVec4:
            return try makeUint32Array(
                gl.backend.getUniformuiv(program.handle, location: location, count: 4),
                in: js
            )
        default:
            return .number(
                Double(gl.backend.getUniformfv(program.handle, location: location, count: 1).first ?? 0)
            )
        }
    }

    // MARK: - Uniforms

    private static func installUniformMethods(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("uniform1f", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform1f(loc, try Self.floatArg(args, 1, in: realm.context))
            return .undefined
        }
        api.method("uniform2f", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform2f(
                loc,
                try Self.floatArg(args, 1, in: realm.context),
                try Self.floatArg(args, 2, in: realm.context)
            )
            return .undefined
        }
        api.method("uniform3f", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform3f(
                loc,
                try Self.floatArg(args, 1, in: realm.context),
                try Self.floatArg(args, 2, in: realm.context),
                try Self.floatArg(args, 3, in: realm.context)
            )
            return .undefined
        }
        api.method("uniform4f", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform4f(
                loc,
                try Self.floatArg(args, 1, in: realm.context),
                try Self.floatArg(args, 2, in: realm.context),
                try Self.floatArg(args, 3, in: realm.context),
                try Self.floatArg(args, 4, in: realm.context)
            )
            return .undefined
        }

        api.method("uniform1i", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform1i(loc, try Self.int32Arg(args, 1, in: realm.context))
            return .undefined
        }
        api.method("uniform2i", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform2i(
                loc,
                try Self.int32Arg(args, 1, in: realm.context),
                try Self.int32Arg(args, 2, in: realm.context)
            )
            return .undefined
        }
        api.method("uniform3i", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform3i(
                loc,
                try Self.int32Arg(args, 1, in: realm.context),
                try Self.int32Arg(args, 2, in: realm.context),
                try Self.int32Arg(args, 3, in: realm.context)
            )
            return .undefined
        }
        api.method("uniform4i", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform4i(
                loc,
                try Self.int32Arg(args, 1, in: realm.context),
                try Self.int32Arg(args, 2, in: realm.context),
                try Self.int32Arg(args, 3, in: realm.context),
                try Self.int32Arg(args, 4, in: realm.context)
            )
            return .undefined
        }

        func installFloatVectorUniform(
            _ name: String,
            width: Int,
            upload: @escaping (WebGLBackend, Int32, UnsafeBufferPointer<Float>) -> Void
        ) {
            api.method(name, length: 2) { [weak realm] receiver, args in
                guard let realm else { return .undefined }
                let gl = try WebGLContext.from(receiver)
                guard !gl.isContextLost, args.count >= 2,
                    let loc = Self.resolveUniformLocation(args[0], gl: gl)
                else { return .undefined }
                let srcOffset =
                    (isWebGL2Interface && args.count >= 3)
                    ? try Self.intOffsetArg(args, 2, in: realm.context) : 0
                let srcLength =
                    (isWebGL2Interface && args.count >= 4)
                    ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
                try Self.withFloatSequence(
                    args[1],
                    srcOffset: srcOffset,
                    srcLength: srcLength,
                    in: realm.context,
                    gl: gl
                ) { values in
                    guard !values.isEmpty, values.count.isMultiple(of: width) else {
                        gl.recordError(WebGLConstants.invalidValue)
                        return
                    }
                    upload(gl.backend, loc, values)
                }
                return .undefined
            }
        }
        installFloatVectorUniform("uniform1fv", width: 1) { $0.uniform1fv($1, $2) }
        installFloatVectorUniform("uniform2fv", width: 2) { $0.uniform2fv($1, $2) }
        installFloatVectorUniform("uniform3fv", width: 3) { $0.uniform3fv($1, $2) }
        installFloatVectorUniform("uniform4fv", width: 4) { $0.uniform4fv($1, $2) }

        func installIntVectorUniform(
            _ name: String,
            width: Int,
            upload: @escaping (WebGLBackend, Int32, UnsafeBufferPointer<Int32>) -> Void
        ) {
            api.method(name, length: 2) { [weak realm] receiver, args in
                guard let realm else { return .undefined }
                let gl = try WebGLContext.from(receiver)
                guard !gl.isContextLost, args.count >= 2,
                    let loc = Self.resolveUniformLocation(args[0], gl: gl)
                else { return .undefined }
                let srcOffset =
                    (isWebGL2Interface && args.count >= 3)
                    ? try Self.intOffsetArg(args, 2, in: realm.context) : 0
                let srcLength =
                    (isWebGL2Interface && args.count >= 4)
                    ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
                try Self.withInt32Sequence(
                    args[1],
                    srcOffset: srcOffset,
                    srcLength: srcLength,
                    in: realm.context,
                    gl: gl
                ) { values in
                    guard !values.isEmpty, values.count.isMultiple(of: width) else {
                        gl.recordError(WebGLConstants.invalidValue)
                        return
                    }
                    upload(gl.backend, loc, values)
                }
                return .undefined
            }
        }
        installIntVectorUniform("uniform1iv", width: 1) { $0.uniform1iv($1, $2) }
        installIntVectorUniform("uniform2iv", width: 2) { $0.uniform2iv($1, $2) }
        installIntVectorUniform("uniform3iv", width: 3) { $0.uniform3iv($1, $2) }
        installIntVectorUniform("uniform4iv", width: 4) { $0.uniform4iv($1, $2) }

        func installMatrixUniform(
            _ name: String,
            elementsPerMatrix: Int,
            upload: @escaping (WebGLBackend, Int32, Bool, UnsafeBufferPointer<Float>) -> Void
        ) {
            api.method(name, length: 3) { [weak realm] receiver, args in
                guard let realm else { return .undefined }
                let gl = try WebGLContext.from(receiver)
                guard !gl.isContextLost, args.count >= 3,
                    let loc = Self.resolveUniformLocation(args[0], gl: gl)
                else { return .undefined }
                let transpose = args[1].isTruthy
                if !gl.isWebGL2 && transpose {
                    gl.recordError(WebGLConstants.invalidValue)
                    return .undefined
                }
                let srcOffset =
                    (isWebGL2Interface && args.count >= 4)
                    ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
                let srcLength =
                    (isWebGL2Interface && args.count >= 5)
                    ? try Self.intOffsetArg(args, 4, in: realm.context) : 0
                try Self.withFloatSequence(
                    args[2],
                    srcOffset: srcOffset,
                    srcLength: srcLength,
                    in: realm.context,
                    gl: gl
                ) { values in
                    guard !values.isEmpty, values.count.isMultiple(of: elementsPerMatrix) else {
                        gl.recordError(WebGLConstants.invalidValue)
                        return
                    }
                    upload(gl.backend, loc, transpose, values)
                }
                return .undefined
            }
        }
        installMatrixUniform("uniformMatrix2fv", elementsPerMatrix: 4) {
            $0.uniformMatrix2fv($1, transpose: $2, values: $3)
        }
        installMatrixUniform("uniformMatrix3fv", elementsPerMatrix: 9) {
            $0.uniformMatrix3fv($1, transpose: $2, values: $3)
        }
        installMatrixUniform("uniformMatrix4fv", elementsPerMatrix: 16) {
            $0.uniformMatrix4fv($1, transpose: $2, values: $3)
        }

        if isWebGL2Interface {
            installMatrixUniform("uniformMatrix2x3fv", elementsPerMatrix: 6) {
                $0.uniformMatrix2x3fv($1, transpose: $2, values: $3)
            }
            installMatrixUniform("uniformMatrix3x2fv", elementsPerMatrix: 6) {
                $0.uniformMatrix3x2fv($1, transpose: $2, values: $3)
            }
            installMatrixUniform("uniformMatrix2x4fv", elementsPerMatrix: 8) {
                $0.uniformMatrix2x4fv($1, transpose: $2, values: $3)
            }
            installMatrixUniform("uniformMatrix4x2fv", elementsPerMatrix: 8) {
                $0.uniformMatrix4x2fv($1, transpose: $2, values: $3)
            }
            installMatrixUniform("uniformMatrix3x4fv", elementsPerMatrix: 12) {
                $0.uniformMatrix3x4fv($1, transpose: $2, values: $3)
            }
            installMatrixUniform("uniformMatrix4x3fv", elementsPerMatrix: 12) {
                $0.uniformMatrix4x3fv($1, transpose: $2, values: $3)
            }
        }
    }

    // MARK: - Vertex Attributes

    private static func installVertexAttribMethods(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("enableVertexAttribArray", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.enableVertexAttribArray(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("disableVertexAttribArray", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.disableVertexAttribArray(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("vertexAttribPointer", length: 6) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 6 else { return .undefined }
            let index = try Self.uint32Arg(args, 0, in: realm.context)
            let size = try Self.int32Arg(args, 1, in: realm.context)
            let type = try Self.uint32Arg(args, 2, in: realm.context)
            let normalized = args[3].isTruthy
            let stride = try Self.int32Arg(args, 4, in: realm.context)
            let offset = try Self.intOffsetArg(args, 5, in: realm.context)
            guard stride >= 0, offset >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.setVertexAttribBuffer(gl.boundBuffer(for: WebGLConstants.arrayBuffer), for: index)
            gl.backend.vertexAttribPointer(
                index: index,
                size: size,
                type: type,
                normalized: normalized,
                stride: stride,
                offset: offset
            )
            return .undefined
        }

        api.method("vertexAttrib1f", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.vertexAttrib1f(
                try Self.uint32Arg(args, 0, in: realm.context),
                try Self.floatArg(args, 1, in: realm.context)
            )
            return .undefined
        }
        api.method("vertexAttrib2f", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.vertexAttrib2f(
                try Self.uint32Arg(args, 0, in: realm.context),
                try Self.floatArg(args, 1, in: realm.context),
                try Self.floatArg(args, 2, in: realm.context)
            )
            return .undefined
        }
        api.method("vertexAttrib3f", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.vertexAttrib3f(
                try Self.uint32Arg(args, 0, in: realm.context),
                try Self.floatArg(args, 1, in: realm.context),
                try Self.floatArg(args, 2, in: realm.context),
                try Self.floatArg(args, 3, in: realm.context)
            )
            return .undefined
        }
        api.method("vertexAttrib4f", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.vertexAttrib4f(
                try Self.uint32Arg(args, 0, in: realm.context),
                try Self.floatArg(args, 1, in: realm.context),
                try Self.floatArg(args, 2, in: realm.context),
                try Self.floatArg(args, 3, in: realm.context),
                try Self.floatArg(args, 4, in: realm.context)
            )
            return .undefined
        }

        func installVertexAttribFv(_ name: String, count: Int) {
            api.method(name, length: 2) { [weak realm] receiver, args in
                guard let realm else { return .undefined }
                let gl = try WebGLContext.from(receiver)
                guard !gl.isContextLost, args.count >= 2 else { return .undefined }
                let index = try Self.uint32Arg(args, 0, in: realm.context)
                var enough = false
                let ok = try Self.withFloatSequence(
                    args[1],
                    srcOffset: 0,
                    srcLength: 0,
                    in: realm.context,
                    gl: gl
                ) { values in
                    guard values.count >= count else { return }
                    enough = true
                    switch count {
                    case 1: gl.backend.vertexAttrib1f(index, values[0])
                    case 2: gl.backend.vertexAttrib2f(index, values[0], values[1])
                    case 3: gl.backend.vertexAttrib3f(index, values[0], values[1], values[2])
                    default: gl.backend.vertexAttrib4f(index, values[0], values[1], values[2], values[3])
                    }
                }
                if !ok || !enough {
                    gl.recordError(WebGLConstants.invalidValue)
                }
                return .undefined
            }
        }
        installVertexAttribFv("vertexAttrib1fv", count: 1)
        installVertexAttribFv("vertexAttrib2fv", count: 2)
        installVertexAttribFv("vertexAttrib3fv", count: 3)
        installVertexAttribFv("vertexAttrib4fv", count: 4)

        api.method("getVertexAttrib", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let index = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            switch pname {
            case WebGLConstants.vertexAttribArrayBufferBinding:
                return gl.vertexAttribBuffer(for: index).map(JSValue.object) ?? .null
            case WebGLConstants.vertexAttribArrayEnabled, WebGLConstants.vertexAttribArrayNormalized:
                return .boolean(gl.backend.getVertexAttribInt(index: index, pname: pname) != 0)
            case WebGLConstants.vertexAttribArrayInteger where isWebGL2Interface:
                return .boolean(gl.backend.getVertexAttribInt(index: index, pname: pname) != 0)
            case WebGLConstants.vertexAttribArraySize, WebGLConstants.vertexAttribArrayStride,
                WebGLConstants.vertexAttribArrayType:
                return .number(Double(gl.backend.getVertexAttribInt(index: index, pname: pname)))
            case WebGLConstants.vertexAttribArrayDivisor:
                guard isWebGL2Interface || gl.extensions.isEnabled("ANGLE_instanced_arrays") else {
                    gl.recordError(WebGLConstants.invalidEnum)
                    return .null
                }
                return .number(Double(gl.backend.getVertexAttribInt(index: index, pname: pname)))
            case WebGLConstants.currentVertexAttrib:
                let vals = gl.backend.getVertexAttribFloats(index: index, pname: pname)
                return try Self.makeFloat32Array(vals, in: realm.context)
            default:
                gl.recordError(WebGLConstants.invalidEnum)
                return .null
            }
        }

        api.method("getVertexAttribOffset", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .number(0) }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .number(0) }
            let index = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            guard pname == WebGLConstants.vertexAttribArrayPointer else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .number(0)
            }
            return .number(Double(gl.backend.getVertexAttribOffset(index: index)))
        }
    }

    // MARK: - Textures

    private static func installTextureMethods(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("createTexture", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createTexture()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.texture)
            obj.hostState = WebGLTextureState(handle: handle, context: gl)
            return .object(obj)
        }

        api.method("deleteTexture", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLTextureState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                for (unit, var map) in gl.boundTextures {
                    for (target, bound) in map where bound === obj {
                        map.removeValue(forKey: target)
                    }
                    gl.boundTextures[unit] = map
                }
                gl.backend.deleteTexture(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }

        api.method("isTexture", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let state = Self.requireTexture(args.first, gl: gl),
                !state.deleted, state.everBound
            else { return .boolean(false) }
            return .boolean(gl.backend.isTexture(state.handle))
        }

        api.method("activeTexture", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let unitEnum = try Self.uint32Arg(args, 0, in: realm.context)
            let maxUnits = UInt32(max(8, gl.backend.getInteger(WebGLConstants.maxCombinedTextureImageUnits)))
            guard unitEnum >= WebGLConstants.texture0 && unitEnum < WebGLConstants.texture0 + maxUnits else {
                gl.recordError(WebGLConstants.invalidEnum)
                return .undefined
            }
            gl.activeTextureUnit = unitEnum - WebGLConstants.texture0
            gl.backend.activeTexture(unitEnum)
            return .undefined
        }

        api.method("bindTexture", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let texArg = args.count > 1 ? args[1] : .null
            switch texArg {
            case .null, .undefined:
                gl.setBoundTexture(nil, for: target)
                gl.backend.bindTexture(target, 0)
            case .object(let obj):
                guard let state = obj.hostState as? WebGLTextureState, state.context === gl, !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                gl.setBoundTexture(obj, for: target)
                gl.backend.bindTexture(target, state.handle)
            default:
                gl.recordError(WebGLConstants.invalidOperation)
            }
            return .undefined
        }

        api.method("texImage2D", length: 6) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            try Self.handleTexImage2D(args, gl: gl, realm: realm, isWebGL2: isWebGL2Interface)
            return .undefined
        }

        api.method("texSubImage2D", length: 7) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            try Self.handleTexSubImage2D(args, gl: gl, realm: realm, isWebGL2: isWebGL2Interface)
            return .undefined
        }

        api.method("copyTexImage2D", length: 8) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 8 else { return .undefined }
            gl.backend.copyTexImage2D(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                level: try Self.int32Arg(args, 1, in: realm.context),
                internalFormat: try Self.uint32Arg(args, 2, in: realm.context),
                x: try Self.int32Arg(args, 3, in: realm.context),
                y: try Self.int32Arg(args, 4, in: realm.context),
                width: try Self.int32Arg(args, 5, in: realm.context),
                height: try Self.int32Arg(args, 6, in: realm.context),
                border: try Self.int32Arg(args, 7, in: realm.context)
            )
            return .undefined
        }

        api.method("copyTexSubImage2D", length: 8) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 8 else { return .undefined }
            gl.backend.copyTexSubImage2D(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                level: try Self.int32Arg(args, 1, in: realm.context),
                xoffset: try Self.int32Arg(args, 2, in: realm.context),
                yoffset: try Self.int32Arg(args, 3, in: realm.context),
                x: try Self.int32Arg(args, 4, in: realm.context),
                y: try Self.int32Arg(args, 5, in: realm.context),
                width: try Self.int32Arg(args, 6, in: realm.context),
                height: try Self.int32Arg(args, 7, in: realm.context)
            )
            return .undefined
        }

        api.method("compressedTexImage2D", length: 7) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 7 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let level = try Self.int32Arg(args, 1, in: realm.context)
            let internalFormat = try Self.uint32Arg(args, 2, in: realm.context)
            let width = try Self.int32Arg(args, 3, in: realm.context)
            let height = try Self.int32Arg(args, 4, in: realm.context)
            let border = try Self.int32Arg(args, 5, in: realm.context)
            if isWebGL2Interface, case .number = args[6] {
                let imageSize = try Self.int32Arg(args, 6, in: realm.context)
                let offset = try Self.intOffsetArg(args, 7, in: realm.context)
                gl.backend.compressedTexImage2DPBO(
                    target: target,
                    level: level,
                    internalFormat: internalFormat,
                    width: width,
                    height: height,
                    border: border,
                    imageSize: imageSize,
                    offset: offset
                )
            } else {
                let srcOffset =
                    (isWebGL2Interface && args.count >= 8)
                    ? try Self.intOffsetArg(args, 7, in: realm.context) : 0
                let srcLength =
                    (isWebGL2Interface && args.count >= 9)
                    ? try Self.intOffsetArg(args, 8, in: realm.context) : 0
                try Self.withBufferSourceSlice(
                    args[6],
                    srcOffset: srcOffset,
                    length: srcLength,
                    in: realm.context,
                    gl: gl
                ) { raw in
                    gl.backend.compressedTexImage2D(
                        target: target,
                        level: level,
                        internalFormat: internalFormat,
                        width: width,
                        height: height,
                        border: border,
                        data: raw
                    )
                }
            }
            return .undefined
        }

        api.method("compressedTexSubImage2D", length: 8) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 8 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let level = try Self.int32Arg(args, 1, in: realm.context)
            let xoffset = try Self.int32Arg(args, 2, in: realm.context)
            let yoffset = try Self.int32Arg(args, 3, in: realm.context)
            let width = try Self.int32Arg(args, 4, in: realm.context)
            let height = try Self.int32Arg(args, 5, in: realm.context)
            let format = try Self.uint32Arg(args, 6, in: realm.context)
            if isWebGL2Interface, case .number = args[7] {
                let imageSize = try Self.int32Arg(args, 7, in: realm.context)
                let offset = try Self.intOffsetArg(args, 8, in: realm.context)
                gl.backend.compressedTexSubImage2DPBO(
                    target: target,
                    level: level,
                    xoffset: xoffset,
                    yoffset: yoffset,
                    width: width,
                    height: height,
                    format: format,
                    imageSize: imageSize,
                    offset: offset
                )
            } else {
                let srcOffset =
                    (isWebGL2Interface && args.count >= 9)
                    ? try Self.intOffsetArg(args, 8, in: realm.context) : 0
                let srcLength =
                    (isWebGL2Interface && args.count >= 10)
                    ? try Self.intOffsetArg(args, 9, in: realm.context) : 0
                try Self.withBufferSourceSlice(
                    args[7],
                    srcOffset: srcOffset,
                    length: srcLength,
                    in: realm.context,
                    gl: gl
                ) { raw in
                    gl.backend.compressedTexSubImage2D(
                        target: target,
                        level: level,
                        xoffset: xoffset,
                        yoffset: yoffset,
                        width: width,
                        height: height,
                        format: format,
                        data: raw
                    )
                }
            }
            return .undefined
        }

        api.method("generateMipmap", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.generateMipmap(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("texParameteri", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            let param = try Self.int32Arg(args, 2, in: realm.context)
            if pname == WebGLConstants.textureMaxAnisotropyEXT && !gl.extensions.isAnisotropicFilteringEnabled
            {
                gl.recordError(WebGLConstants.invalidEnum)
                return .undefined
            }
            gl.backend.texParameteri(target, pname: pname, param: param)
            return .undefined
        }

        api.method("texParameterf", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            let param = try Self.floatArg(args, 2, in: realm.context)
            if pname == WebGLConstants.textureMaxAnisotropyEXT && !gl.extensions.isAnisotropicFilteringEnabled
            {
                gl.recordError(WebGLConstants.invalidEnum)
                return .undefined
            }
            gl.backend.texParameterf(target, pname: pname, param: param)
            return .undefined
        }

        api.method("getTexParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            switch pname {
            case WebGLConstants.textureMaxAnisotropyEXT:
                guard gl.extensions.isAnisotropicFilteringEnabled else {
                    gl.recordError(WebGLConstants.invalidEnum)
                    return .null
                }
                return .number(Double(gl.backend.getTexParameterFloat(target, pname: pname)))
            case WebGLConstants.textureMinLod where isWebGL2Interface,
                WebGLConstants.textureMaxLod where isWebGL2Interface:
                return .number(Double(gl.backend.getTexParameterFloat(target, pname: pname)))
            case WebGLConstants.textureImmutableFormat where isWebGL2Interface:
                return .boolean(gl.backend.getTexParameterInt(target, pname: pname) != 0)
            default:
                return .number(Double(gl.backend.getTexParameterInt(target, pname: pname)))
            }
        }
    }

    private static func handleTexImage2D(
        _ args: [JSValue],
        gl: WebGLContext,
        realm: CanvasRealm,
        isWebGL2: Bool
    ) throws {
        let js = realm.context
        if args.count == 6 {
            // (target, level, internalformat, format, type, source)
            let target = try uint32Arg(args, 0, in: js)
            let level = try int32Arg(args, 1, in: js)
            let internalFormat = try uint32Arg(args, 2, in: js)
            let format = try uint32Arg(args, 3, in: js)
            let type = try uint32Arg(args, 4, in: js)
            guard let source = try WebGLPixelStore.extractDOMSource(args[5], realm: realm) else {
                throw JSError.type("Unsupported texImage2D source")
            }
            guard
                let converted = gl.pixelStore.convertDOMSource(
                    source,
                    targetWidth: nil,
                    targetHeight: nil,
                    format: format,
                    type: type,
                    isWebGL2: gl.isWebGL2
                )
            else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            gl.pixelStore.withTightUnpack(isWebGL2: gl.isWebGL2, backend: gl.backend) {
                converted.bytes.withUnsafeBytes { raw in
                    gl.backend.texImage2D(
                        target: target,
                        level: level,
                        internalFormat: internalFormat,
                        width: Int32(converted.width),
                        height: Int32(converted.height),
                        border: 0,
                        format: format,
                        type: type,
                        data: raw
                    )
                }
            }
            return
        }

        guard args.count >= 9 else {
            throw JSError.type("texImage2D requires 6, 9, or 10 arguments")
        }

        let target = try uint32Arg(args, 0, in: js)
        let level = try int32Arg(args, 1, in: js)
        let internalFormat = try uint32Arg(args, 2, in: js)
        let width = try int32Arg(args, 3, in: js)
        let height = try int32Arg(args, 4, in: js)
        let border = try int32Arg(args, 5, in: js)
        let format = try uint32Arg(args, 6, in: js)
        let type = try uint32Arg(args, 7, in: js)
        let pixelsArg = args[8]

        guard width >= 0, height >= 0, border == 0 else {
            gl.recordError(WebGLConstants.invalidValue)
            return
        }

        switch pixelsArg {
        case .null, .undefined:
            gl.backend.texImage2D(
                target: target,
                level: level,
                internalFormat: internalFormat,
                width: width,
                height: height,
                border: border,
                format: format,
                type: type,
                data: nil
            )
            return

        case .number where isWebGL2:
            let pboOffset = try intOffsetArg(args, 8, in: js)
            guard pboOffset >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            gl.backend.texImage2DPBO(
                target: target,
                level: level,
                internalFormat: internalFormat,
                width: width,
                height: height,
                border: border,
                format: format,
                type: type,
                offset: pboOffset
            )
            return

        default:
            break
        }

        // Check DOM/image source (WebGL 2 9-arg overload)
        if let source = try WebGLPixelStore.extractDOMSource(pixelsArg, realm: realm) {
            guard
                let converted = gl.pixelStore.convertDOMSource(
                    source,
                    targetWidth: Int(width),
                    targetHeight: Int(height),
                    format: format,
                    type: type,
                    isWebGL2: gl.isWebGL2
                )
            else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            gl.pixelStore.withTightUnpack(isWebGL2: gl.isWebGL2, backend: gl.backend) {
                converted.bytes.withUnsafeBytes { raw in
                    gl.backend.texImage2D(
                        target: target,
                        level: level,
                        internalFormat: internalFormat,
                        width: width,
                        height: height,
                        border: border,
                        format: format,
                        type: type,
                        data: raw
                    )
                }
            }
            return
        }

        // ArrayBufferView source
        let srcOffset = (isWebGL2 && args.count >= 10) ? try intOffsetArg(args, 9, in: js) : 0
        try withBufferSourceSlice(
            pixelsArg,
            srcOffset: srcOffset,
            length: 0,
            in: js,
            gl: gl
        ) { rawBytes in
            if gl.pixelStore.unpackFlipY || gl.pixelStore.unpackPremultiplyAlpha {
                guard
                    let transformed = gl.pixelStore.transformTypedArrayPixels(
                        rawBytes,
                        width: Int(width),
                        height: Int(height),
                        depth: 1,
                        format: format,
                        type: type,
                        isWebGL2: gl.isWebGL2
                    )
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return
                }
                gl.pixelStore.withTightUnpack(isWebGL2: gl.isWebGL2, backend: gl.backend) {
                    transformed.withUnsafeBytes { raw in
                        gl.backend.texImage2D(
                            target: target,
                            level: level,
                            internalFormat: internalFormat,
                            width: width,
                            height: height,
                            border: border,
                            format: format,
                            type: type,
                            data: raw
                        )
                    }
                }
            } else {
                gl.backend.texImage2D(
                    target: target,
                    level: level,
                    internalFormat: internalFormat,
                    width: width,
                    height: height,
                    border: border,
                    format: format,
                    type: type,
                    data: rawBytes
                )
            }
        }
    }

    private static func handleTexSubImage2D(
        _ args: [JSValue],
        gl: WebGLContext,
        realm: CanvasRealm,
        isWebGL2: Bool
    ) throws {
        let js = realm.context
        if args.count == 7 {
            // (target, level, xoffset, yoffset, format, type, source)
            let target = try uint32Arg(args, 0, in: js)
            let level = try int32Arg(args, 1, in: js)
            let xoffset = try int32Arg(args, 2, in: js)
            let yoffset = try int32Arg(args, 3, in: js)
            let format = try uint32Arg(args, 4, in: js)
            let type = try uint32Arg(args, 5, in: js)
            guard let source = try WebGLPixelStore.extractDOMSource(args[6], realm: realm) else {
                throw JSError.type("Unsupported texSubImage2D source")
            }
            guard
                let converted = gl.pixelStore.convertDOMSource(
                    source,
                    targetWidth: nil,
                    targetHeight: nil,
                    format: format,
                    type: type,
                    isWebGL2: gl.isWebGL2
                )
            else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            gl.pixelStore.withTightUnpack(isWebGL2: gl.isWebGL2, backend: gl.backend) {
                converted.bytes.withUnsafeBytes { raw in
                    gl.backend.texSubImage2D(
                        target: target,
                        level: level,
                        xoffset: xoffset,
                        yoffset: yoffset,
                        width: Int32(converted.width),
                        height: Int32(converted.height),
                        format: format,
                        type: type,
                        data: raw
                    )
                }
            }
            return
        }

        guard args.count >= 9 else {
            throw JSError.type("texSubImage2D requires 7, 9, or 10 arguments")
        }

        let target = try uint32Arg(args, 0, in: js)
        let level = try int32Arg(args, 1, in: js)
        let xoffset = try int32Arg(args, 2, in: js)
        let yoffset = try int32Arg(args, 3, in: js)
        let width = try int32Arg(args, 4, in: js)
        let height = try int32Arg(args, 5, in: js)
        let format = try uint32Arg(args, 6, in: js)
        let type = try uint32Arg(args, 7, in: js)
        let pixelsArg = args[8]

        guard width >= 0, height >= 0 else {
            gl.recordError(WebGLConstants.invalidValue)
            return
        }

        if isWebGL2, case .number = pixelsArg {
            let pboOffset = try intOffsetArg(args, 8, in: js)
            gl.backend.texSubImage2DPBO(
                target: target,
                level: level,
                xoffset: xoffset,
                yoffset: yoffset,
                width: width,
                height: height,
                format: format,
                type: type,
                offset: pboOffset
            )
            return
        }

        if let source = try WebGLPixelStore.extractDOMSource(pixelsArg, realm: realm) {
            guard
                let converted = gl.pixelStore.convertDOMSource(
                    source,
                    targetWidth: Int(width),
                    targetHeight: Int(height),
                    format: format,
                    type: type,
                    isWebGL2: gl.isWebGL2
                )
            else {
                gl.recordError(WebGLConstants.invalidValue)
                return
            }
            gl.pixelStore.withTightUnpack(isWebGL2: gl.isWebGL2, backend: gl.backend) {
                converted.bytes.withUnsafeBytes { raw in
                    gl.backend.texSubImage2D(
                        target: target,
                        level: level,
                        xoffset: xoffset,
                        yoffset: yoffset,
                        width: width,
                        height: height,
                        format: format,
                        type: type,
                        data: raw
                    )
                }
            }
            return
        }

        switch pixelsArg {
        case .null, .undefined:
            gl.recordError(WebGLConstants.invalidValue)
            return
        default:
            break
        }

        let srcOffset = (isWebGL2 && args.count >= 10) ? try intOffsetArg(args, 9, in: js) : 0
        try withBufferSourceSlice(
            pixelsArg,
            srcOffset: srcOffset,
            length: 0,
            in: js,
            gl: gl
        ) { rawBytes in
            if gl.pixelStore.unpackFlipY || gl.pixelStore.unpackPremultiplyAlpha {
                guard
                    let transformed = gl.pixelStore.transformTypedArrayPixels(
                        rawBytes,
                        width: Int(width),
                        height: Int(height),
                        depth: 1,
                        format: format,
                        type: type,
                        isWebGL2: gl.isWebGL2
                    )
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return
                }
                gl.pixelStore.withTightUnpack(isWebGL2: gl.isWebGL2, backend: gl.backend) {
                    transformed.withUnsafeBytes { raw in
                        gl.backend.texSubImage2D(
                            target: target,
                            level: level,
                            xoffset: xoffset,
                            yoffset: yoffset,
                            width: width,
                            height: height,
                            format: format,
                            type: type,
                            data: raw
                        )
                    }
                }
            } else {
                gl.backend.texSubImage2D(
                    target: target,
                    level: level,
                    xoffset: xoffset,
                    yoffset: yoffset,
                    width: width,
                    height: height,
                    format: format,
                    type: type,
                    data: rawBytes
                )
            }
        }
    }

    // MARK: - Framebuffers & Renderbuffers

    private static func installFramebufferMethods(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("createFramebuffer", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createFramebuffer()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.framebuffer)
            obj.hostState = WebGLFramebufferState(handle: handle, context: gl)
            return .object(obj)
        }

        api.method("deleteFramebuffer", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLFramebufferState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                if gl.boundDrawFramebuffer === obj { gl.boundDrawFramebuffer = nil }
                if gl.boundReadFramebuffer === obj { gl.boundReadFramebuffer = nil }
                gl.framebufferAttachments.removeValue(forKey: state.handle)
                gl.backend.deleteFramebuffer(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }

        api.method("isFramebuffer", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let state = Self.requireFramebuffer(args.first, gl: gl),
                !state.deleted, state.everBound
            else { return .boolean(false) }
            return .boolean(gl.backend.isFramebuffer(state.handle))
        }

        api.method("bindFramebuffer", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let fbArg = args.count > 1 ? args[1] : .null
            let boundObj: JSObject?
            let handle: UInt32
            switch fbArg {
            case .null, .undefined:
                boundObj = nil
                handle = 0
            case .object(let obj):
                guard let state = obj.hostState as? WebGLFramebufferState, state.context === gl,
                    !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                boundObj = obj
                handle = state.handle
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }

            switch target {
            case WebGLConstants.framebuffer:
                gl.boundDrawFramebuffer = boundObj
                gl.boundReadFramebuffer = boundObj
            case WebGLConstants.drawFramebuffer where isWebGL2Interface:
                gl.boundDrawFramebuffer = boundObj
            case WebGLConstants.readFramebuffer where isWebGL2Interface:
                gl.boundReadFramebuffer = boundObj
            default:
                gl.recordError(WebGLConstants.invalidEnum)
                return .undefined
            }
            gl.backend.bindFramebuffer(target, handle)
            return .undefined
        }

        api.method("framebufferTexture2D", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let attachment = try Self.uint32Arg(args, 1, in: realm.context)
            let textarget = try Self.uint32Arg(args, 2, in: realm.context)
            let level = try Self.int32Arg(args, 4, in: realm.context)
            guard level >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            if !gl.isWebGL2, level != 0, !gl.extensions.isEnabled("OES_fbo_render_mipmap") {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let texHandle: UInt32
            let texObj: JSObject?
            switch args[3] {
            case .null, .undefined:
                texHandle = 0
                texObj = nil
            case .object(let obj):
                guard let state = obj.hostState as? WebGLTextureState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                texHandle = state.handle
                texObj = obj
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            let fboHandle =
                (target == WebGLConstants.readFramebuffer)
                ? gl.boundReadFramebufferHandle : gl.boundDrawFramebufferHandle
            if fboHandle != 0 {
                var map = gl.framebufferAttachments[fboHandle] ?? [:]
                map[attachment] = texObj
                gl.framebufferAttachments[fboHandle] = map
            }
            gl.backend.framebufferTexture2D(
                target: target,
                attachment: attachment,
                texTarget: textarget,
                texture: texHandle,
                level: level
            )
            return .undefined
        }

        api.method("framebufferRenderbuffer", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 4 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let attachment = try Self.uint32Arg(args, 1, in: realm.context)
            let rbTarget = try Self.uint32Arg(args, 2, in: realm.context)
            let rbHandle: UInt32
            let rbObj: JSObject?
            switch args[3] {
            case .null, .undefined:
                rbHandle = 0
                rbObj = nil
            case .object(let obj):
                guard let state = obj.hostState as? WebGLRenderbufferState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                rbHandle = state.handle
                rbObj = obj
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            let fboHandle =
                (target == WebGLConstants.readFramebuffer)
                ? gl.boundReadFramebufferHandle : gl.boundDrawFramebufferHandle
            if fboHandle != 0 {
                var map = gl.framebufferAttachments[fboHandle] ?? [:]
                map[attachment] = rbObj
                gl.framebufferAttachments[fboHandle] = map
            }
            gl.backend.framebufferRenderbuffer(
                target: target,
                attachment: attachment,
                renderbufferTarget: rbTarget,
                renderbuffer: rbHandle
            )
            return .undefined
        }

        api.method("checkFramebufferStatus", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .number(0) }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .number(0) }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            return .number(Double(gl.backend.checkFramebufferStatus(target)))
        }

        api.method("getFramebufferAttachmentParameter", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .null }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let attachment = try Self.uint32Arg(args, 1, in: realm.context)
            let pname = try Self.uint32Arg(args, 2, in: realm.context)
            if pname == WebGLConstants.framebufferAttachmentObjectName {
                let fboHandle =
                    (target == WebGLConstants.readFramebuffer)
                    ? gl.boundReadFramebufferHandle : gl.boundDrawFramebufferHandle
                return gl.framebufferAttachments[fboHandle]?[attachment].map(JSValue.object) ?? .null
            }
            return .number(
                Double(
                    gl.backend.getFramebufferAttachmentParameter(
                        target: target,
                        attachment: attachment,
                        pname: pname
                    )
                )
            )
        }

        api.method("createRenderbuffer", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createRenderbuffer()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.renderbuffer)
            obj.hostState = WebGLRenderbufferState(handle: handle, context: gl)
            return .object(obj)
        }

        api.method("deleteRenderbuffer", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLRenderbufferState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                if gl.boundRenderbuffer === obj { gl.boundRenderbuffer = nil }
                gl.backend.deleteRenderbuffer(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }

        api.method("isRenderbuffer", length: 1) { receiver, args in
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, let state = Self.requireRenderbuffer(args.first, gl: gl),
                !state.deleted, state.everBound
            else { return .boolean(false) }
            return .boolean(gl.backend.isRenderbuffer(state.handle))
        }

        api.method("bindRenderbuffer", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let rbArg = args.count > 1 ? args[1] : .null
            switch rbArg {
            case .null, .undefined:
                gl.boundRenderbuffer = nil
                gl.backend.bindRenderbuffer(target, 0)
            case .object(let obj):
                guard let state = obj.hostState as? WebGLRenderbufferState, state.context === gl,
                    !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                gl.boundRenderbuffer = obj
                gl.backend.bindRenderbuffer(target, state.handle)
            default:
                gl.recordError(WebGLConstants.invalidOperation)
            }
            return .undefined
        }

        api.method("renderbufferStorage", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 4 else { return .undefined }
            gl.backend.renderbufferStorage(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                internalFormat: try Self.uint32Arg(args, 1, in: realm.context),
                width: try Self.int32Arg(args, 2, in: realm.context),
                height: try Self.int32Arg(args, 3, in: realm.context)
            )
            return .undefined
        }

        api.method("getRenderbufferParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            return .number(
                Double(
                    gl.backend.getRenderbufferParameter(
                        try Self.uint32Arg(args, 0, in: realm.context),
                        pname: try Self.uint32Arg(args, 1, in: realm.context)
                    )
                )
            )
        }
    }

    // MARK: - Draw, Clear & ReadPixels

    private static func installDrawAndClearMethods(
        on api: JSHostInterface,
        realm: CanvasRealm,
        isWebGL2Interface: Bool
    ) {
        api.method("clear", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.clear(try Self.uint32Arg(args, 0, in: realm.context))
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("clearColor", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.clearColor(
                red: try Self.floatArg(args, 0, in: realm.context),
                green: try Self.floatArg(args, 1, in: realm.context),
                blue: try Self.floatArg(args, 2, in: realm.context),
                alpha: try Self.floatArg(args, 3, in: realm.context)
            )
            return .undefined
        }

        api.method("clearDepth", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.clearDepth(try Self.floatArg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("clearStencil", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.clearStencil(try Self.int32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("drawArrays", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let mode = try Self.uint32Arg(args, 0, in: realm.context)
            let first = try Self.int32Arg(args, 1, in: realm.context)
            let count = try Self.int32Arg(args, 2, in: realm.context)
            guard first >= 0, count >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.drawArrays(mode: mode, first: first, count: count)
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("drawElements", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 4 else { return .undefined }
            let mode = try Self.uint32Arg(args, 0, in: realm.context)
            let count = try Self.int32Arg(args, 1, in: realm.context)
            let type = try Self.uint32Arg(args, 2, in: realm.context)
            let offset = try Self.intOffsetArg(args, 3, in: realm.context)
            guard count >= 0, offset >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.drawElements(mode: mode, count: count, type: type, offset: offset)
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("readPixels", length: 7) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.from(receiver)
            guard !gl.isContextLost, args.count >= 7 else { return .undefined }
            let x = try Self.int32Arg(args, 0, in: realm.context)
            let y = try Self.int32Arg(args, 1, in: realm.context)
            let width = try Self.int32Arg(args, 2, in: realm.context)
            let height = try Self.int32Arg(args, 3, in: realm.context)
            let format = try Self.uint32Arg(args, 4, in: realm.context)
            let type = try Self.uint32Arg(args, 5, in: realm.context)
            guard width >= 0, height >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }

            if isWebGL2Interface, case .number = args[6] {
                let pboOffset = try Self.intOffsetArg(args, 6, in: realm.context)
                guard pboOffset >= 0 else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return .undefined
                }
                gl.backend.readPixelsPBO(
                    x: x,
                    y: y,
                    width: width,
                    height: height,
                    format: format,
                    type: type,
                    offset: pboOffset
                )
                return .undefined
            }

            guard width > 0, height > 0 else { return .undefined }
            let view = try realm.context.bufferView(args[6])
            let dstOffsetElements =
                (isWebGL2Interface && args.count >= 8)
                ? try Self.intOffsetArg(args, 7, in: realm.context) : 0
            guard dstOffsetElements >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let byteOffset = dstOffsetElements * view.elementSize
            guard byteOffset <= view.byteLength else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let available = view.byteLength - byteOffset
            let required =
                gl.pixelStore.readPixelsByteSize(
                    width: Int(width),
                    height: Int(height),
                    format: format,
                    type: type,
                    isWebGL2: gl.isWebGL2
                ) ?? available
            guard available >= required else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            var buffer = [UInt8](repeating: 0, count: required)
            buffer.withUnsafeMutableBytes { raw in
                gl.backend.readPixels(
                    x: x,
                    y: y,
                    width: width,
                    height: height,
                    format: format,
                    type: type,
                    into: raw
                )
            }
            try view.replaceBytes(buffer, at: byteOffset)
            return .undefined
        }
    }

    // MARK: - WebGL 2.0-Only Methods

    private static func installWebGL2OnlyMethods(on api: JSHostInterface, realm: CanvasRealm) {
        // Buffer ops
        api.method("copyBufferSubData", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            let readTarget = try Self.uint32Arg(args, 0, in: realm.context)
            let writeTarget = try Self.uint32Arg(args, 1, in: realm.context)
            let readOffset = try Self.intOffsetArg(args, 2, in: realm.context)
            let writeOffset = try Self.intOffsetArg(args, 3, in: realm.context)
            let size = try Self.intOffsetArg(args, 4, in: realm.context)
            guard readOffset >= 0, writeOffset >= 0, size >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.copyBufferSubData(
                readTarget: readTarget,
                writeTarget: writeTarget,
                readOffset: readOffset,
                writeOffset: writeOffset,
                size: size
            )
            return .undefined
        }

        api.method("getBufferSubData", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let srcByteOffset = try Self.intOffsetArg(args, 1, in: realm.context)
            let dstView = try realm.context.bufferView(args[2])
            let dstOffset = args.count >= 4 ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
            let length = args.count >= 5 ? try Self.intOffsetArg(args, 4, in: realm.context) : 0
            guard srcByteOffset >= 0, dstOffset >= 0, length >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let dstByteStart = dstOffset * dstView.elementSize
            guard dstByteStart <= dstView.byteLength else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let byteCount = length > 0 ? (length * dstView.elementSize) : (dstView.byteLength - dstByteStart)
            guard dstByteStart + byteCount <= dstView.byteLength else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            let data = gl.backend.getBufferSubData(target, offset: srcByteOffset, size: byteCount)
            try dstView.replaceBytes(Array(data), at: dstByteStart)
            return .undefined
        }

        api.method("bindBufferBase", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            let handle: UInt32
            let obj: JSObject?
            switch args[2] {
            case .null, .undefined:
                handle = 0
                obj = nil
            case .object(let o):
                guard let state = o.hostState as? WebGLBufferState, state.context === gl, !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                handle = state.handle
                obj = o
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            gl.setBoundBuffer(obj, for: target)
            var map = gl.indexedBuffers[target] ?? [:]
            map[index] = obj
            gl.indexedBuffers[target] = map
            gl.backend.bindBufferBase(target, index: index, buffer: handle)
            return .undefined
        }

        api.method("bindBufferRange", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            let offset = try Self.intOffsetArg(args, 3, in: realm.context)
            let size = try Self.intOffsetArg(args, 4, in: realm.context)
            let handle: UInt32
            let obj: JSObject?
            switch args[2] {
            case .null, .undefined:
                handle = 0
                obj = nil
            case .object(let o):
                guard let state = o.hostState as? WebGLBufferState, state.context === gl, !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                handle = state.handle
                obj = o
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            gl.setBoundBuffer(obj, for: target)
            var map = gl.indexedBuffers[target] ?? [:]
            map[index] = obj
            gl.indexedBuffers[target] = map
            gl.backend.bindBufferRange(target, index: index, buffer: handle, offset: offset, size: size)
            return .undefined
        }

        api.method("getIndexedParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            switch target {
            case WebGLConstants.uniformBufferBinding:
                return gl.indexedBuffers[WebGLConstants.uniformBuffer]?[index].map(JSValue.object) ?? .null
            case WebGLConstants.transformFeedbackBufferBinding:
                return gl.indexedBuffers[WebGLConstants.transformFeedbackBuffer]?[index].map(JSValue.object)
                    ?? .null
            case WebGLConstants.uniformBufferStart, WebGLConstants.uniformBufferSize,
                WebGLConstants.transformFeedbackBufferStart, WebGLConstants.transformFeedbackBufferSize:
                return .number(Double(gl.backend.getIndexedInteger64(target, index: index)))
            default:
                return .number(Double(gl.backend.getIndexedInteger(target, index: index)))
            }
        }

        // UBOs & Frag Data
        api.method("getFragDataLocation", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .number(-1) }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .number(-1) }
            let name = try realm.context.string(args[1])
            return .number(Double(gl.backend.getFragDataLocation(program.handle, name: name)))
        }

        api.method("getUniformBlockIndex", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .number(Double(WebGLConstants.invalidIndex)) }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .number(Double(WebGLConstants.invalidIndex)) }
            let name = try realm.context.string(args[1])
            return .number(Double(gl.backend.getUniformBlockIndex(program.handle, name: name)))
        }

        api.method("uniformBlockBinding", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .undefined }
            gl.backend.uniformBlockBinding(
                program.handle,
                blockIndex: try Self.uint32Arg(args, 1, in: realm.context),
                binding: try Self.uint32Arg(args, 2, in: realm.context)
            )
            return .undefined
        }

        api.method("getActiveUniformBlockParameter", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .null }
            let blockIndex = try Self.uint32Arg(args, 1, in: realm.context)
            let pname = try Self.uint32Arg(args, 2, in: realm.context)
            let vals = gl.backend.getActiveUniformBlockParameter(
                program.handle,
                blockIndex: blockIndex,
                pname: pname
            )
            switch pname {
            case WebGLConstants.uniformBlockActiveUniformIndices:
                return try Self.makeUint32Array(vals.map { UInt32(bitPattern: $0) }, in: realm.context)
            case WebGLConstants.uniformBlockReferencedByVertexShader,
                WebGLConstants.uniformBlockReferencedByFragmentShader:
                return .boolean((vals.first ?? 0) != 0)
            default:
                return .number(Double(vals.first ?? 0))
            }
        }

        api.method("getActiveUniformBlockName", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .null }
            let blockIndex = try Self.uint32Arg(args, 1, in: realm.context)
            return gl.backend.getActiveUniformBlockName(program.handle, blockIndex: blockIndex).map(
                JSValue.string
            ) ?? .null
        }

        api.method("getUniformIndices", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .null }
            var names: [String] = []
            let ok = try realm.context.forEachIterable(args[1]) { item in
                names.append(try realm.context.string(item))
            }
            guard ok else { throw JSError.type("getUniformIndices requires an array of strings") }
            let indices = gl.backend.getUniformIndices(program.handle, names: names)
            return try realm.context.makeArray(indices.map { .number(Double($0)) })
        }

        api.method("getActiveUniforms", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .null }
            var indices: [UInt32] = []
            let ok = try realm.context.forEachIterable(args[1]) { item in
                indices.append(UInt32(bitPattern: try realm.context.int32(item)))
            }
            guard ok else { throw JSError.type("getActiveUniforms requires an array of indices") }
            let pname = try Self.uint32Arg(args, 2, in: realm.context)
            let values = gl.backend.getActiveUniforms(program.handle, indices: indices, pname: pname)
            if pname == WebGLConstants.uniformIsRowMajor {
                return try realm.context.makeArray(values.map { .boolean($0 != 0) })
            }
            return try realm.context.makeArray(values.map { .number(Double($0)) })
        }

        // Unsigned int uniforms
        api.method("uniform1ui", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform1ui(loc, try Self.uint32Arg(args, 1, in: realm.context))
            return .undefined
        }
        api.method("uniform2ui", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform2ui(
                loc,
                try Self.uint32Arg(args, 1, in: realm.context),
                try Self.uint32Arg(args, 2, in: realm.context)
            )
            return .undefined
        }
        api.method("uniform3ui", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform3ui(
                loc,
                try Self.uint32Arg(args, 1, in: realm.context),
                try Self.uint32Arg(args, 2, in: realm.context),
                try Self.uint32Arg(args, 3, in: realm.context)
            )
            return .undefined
        }
        api.method("uniform4ui", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let loc = Self.resolveUniformLocation(args.first, gl: gl) else {
                return .undefined
            }
            gl.backend.uniform4ui(
                loc,
                try Self.uint32Arg(args, 1, in: realm.context),
                try Self.uint32Arg(args, 2, in: realm.context),
                try Self.uint32Arg(args, 3, in: realm.context),
                try Self.uint32Arg(args, 4, in: realm.context)
            )
            return .undefined
        }

        func installUintVectorUniform(
            _ name: String,
            width: Int,
            upload: @escaping (WebGLBackend, Int32, UnsafeBufferPointer<UInt32>) -> Void
        ) {
            api.method(name, length: 2) { [weak realm] receiver, args in
                guard let realm else { return .undefined }
                let gl = try WebGLContext.fromWebGL2(receiver)
                guard !gl.isContextLost, args.count >= 2,
                    let loc = Self.resolveUniformLocation(args[0], gl: gl)
                else { return .undefined }
                let srcOffset = args.count >= 3 ? try Self.intOffsetArg(args, 2, in: realm.context) : 0
                let srcLength = args.count >= 4 ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
                try Self.withUint32Sequence(
                    args[1],
                    srcOffset: srcOffset,
                    srcLength: srcLength,
                    in: realm.context,
                    gl: gl
                ) { values in
                    guard !values.isEmpty, values.count.isMultiple(of: width) else {
                        gl.recordError(WebGLConstants.invalidValue)
                        return
                    }
                    upload(gl.backend, loc, values)
                }
                return .undefined
            }
        }
        installUintVectorUniform("uniform1uiv", width: 1) { $0.uniform1uiv($1, $2) }
        installUintVectorUniform("uniform2uiv", width: 2) { $0.uniform2uiv($1, $2) }
        installUintVectorUniform("uniform3uiv", width: 3) { $0.uniform3uiv($1, $2) }
        installUintVectorUniform("uniform4uiv", width: 4) { $0.uniform4uiv($1, $2) }

        // VAOs & WebGL 2 Vertex Attribs
        api.method("createVertexArray", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .null }
            return gl.createVertexArrayObject(in: realm)
        }
        api.method("deleteVertexArray", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            if !gl.isContextLost { gl.deleteVertexArrayObject(args.first) }
            return .undefined
        }
        api.method("isVertexArray", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .boolean(false) }
            return .boolean(gl.isVertexArrayObject(args.first))
        }
        api.method("bindVertexArray", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            if !gl.isContextLost { gl.bindVertexArrayObject(args.first) }
            return .undefined
        }

        api.method("vertexAttribIPointer", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            let index = try Self.uint32Arg(args, 0, in: realm.context)
            let size = try Self.int32Arg(args, 1, in: realm.context)
            let type = try Self.uint32Arg(args, 2, in: realm.context)
            let stride = try Self.int32Arg(args, 3, in: realm.context)
            let offset = try Self.intOffsetArg(args, 4, in: realm.context)
            guard stride >= 0, offset >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.setVertexAttribBuffer(gl.boundBuffer(for: WebGLConstants.arrayBuffer), for: index)
            gl.backend.vertexAttribIPointer(
                index: index,
                size: size,
                type: type,
                stride: stride,
                offset: offset
            )
            return .undefined
        }

        api.method("vertexAttribDivisor", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            gl.backend.vertexAttribDivisor(
                index: try Self.uint32Arg(args, 0, in: realm.context),
                divisor: try Self.uint32Arg(args, 1, in: realm.context)
            )
            return .undefined
        }

        api.method("vertexAttribI4i", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            gl.backend.vertexAttribI4i(
                try Self.uint32Arg(args, 0, in: realm.context),
                try Self.int32Arg(args, 1, in: realm.context),
                try Self.int32Arg(args, 2, in: realm.context),
                try Self.int32Arg(args, 3, in: realm.context),
                try Self.int32Arg(args, 4, in: realm.context)
            )
            return .undefined
        }

        api.method("vertexAttribI4ui", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            gl.backend.vertexAttribI4ui(
                try Self.uint32Arg(args, 0, in: realm.context),
                try Self.uint32Arg(args, 1, in: realm.context),
                try Self.uint32Arg(args, 2, in: realm.context),
                try Self.uint32Arg(args, 3, in: realm.context),
                try Self.uint32Arg(args, 4, in: realm.context)
            )
            return .undefined
        }

        api.method("vertexAttribI4iv", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            let index = try Self.uint32Arg(args, 0, in: realm.context)
            var enough = false
            let ok = try Self.withInt32Sequence(
                args[1],
                srcOffset: 0,
                srcLength: 0,
                in: realm.context,
                gl: gl
            ) { vals in
                guard vals.count >= 4 else { return }
                enough = true
                gl.backend.vertexAttribI4i(index, vals[0], vals[1], vals[2], vals[3])
            }
            if !ok || !enough {
                gl.recordError(WebGLConstants.invalidValue)
            }
            return .undefined
        }

        api.method("vertexAttribI4uiv", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            let index = try Self.uint32Arg(args, 0, in: realm.context)
            var enough = false
            let ok = try Self.withUint32Sequence(
                args[1],
                srcOffset: 0,
                srcLength: 0,
                in: realm.context,
                gl: gl
            ) { vals in
                guard vals.count >= 4 else { return }
                enough = true
                gl.backend.vertexAttribI4ui(index, vals[0], vals[1], vals[2], vals[3])
            }
            if !ok || !enough {
                gl.recordError(WebGLConstants.invalidValue)
            }
            return .undefined
        }

        // 3D Textures, Storage & Samplers
        api.method("texStorage2D", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            gl.backend.texStorage2D(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                levels: try Self.int32Arg(args, 1, in: realm.context),
                internalFormat: try Self.uint32Arg(args, 2, in: realm.context),
                width: try Self.int32Arg(args, 3, in: realm.context),
                height: try Self.int32Arg(args, 4, in: realm.context)
            )
            return .undefined
        }

        api.method("texStorage3D", length: 6) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 6 else { return .undefined }
            gl.backend.texStorage3D(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                levels: try Self.int32Arg(args, 1, in: realm.context),
                internalFormat: try Self.uint32Arg(args, 2, in: realm.context),
                width: try Self.int32Arg(args, 3, in: realm.context),
                height: try Self.int32Arg(args, 4, in: realm.context),
                depth: try Self.int32Arg(args, 5, in: realm.context)
            )
            return .undefined
        }

        api.method("texImage3D", length: 10) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 10 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let level = try Self.int32Arg(args, 1, in: realm.context)
            let internalFormat = try Self.uint32Arg(args, 2, in: realm.context)
            let width = try Self.int32Arg(args, 3, in: realm.context)
            let height = try Self.int32Arg(args, 4, in: realm.context)
            let depth = try Self.int32Arg(args, 5, in: realm.context)
            let border = try Self.int32Arg(args, 6, in: realm.context)
            let format = try Self.uint32Arg(args, 7, in: realm.context)
            let type = try Self.uint32Arg(args, 8, in: realm.context)
            let pixelsArg = args[9]

            switch pixelsArg {
            case .null, .undefined:
                gl.backend.texImage3D(
                    target: target,
                    level: level,
                    internalFormat: internalFormat,
                    width: width,
                    height: height,
                    depth: depth,
                    border: border,
                    format: format,
                    type: type,
                    data: nil
                )
            case .number:
                gl.backend.texImage3DPBO(
                    target: target,
                    level: level,
                    internalFormat: internalFormat,
                    width: width,
                    height: height,
                    depth: depth,
                    border: border,
                    format: format,
                    type: type,
                    offset: try Self.intOffsetArg(args, 9, in: realm.context)
                )
            default:
                if let source = try WebGLPixelStore.extractDOMSource(pixelsArg, realm: realm) {
                    guard
                        let converted = gl.pixelStore.convertDOMSource(
                            source,
                            targetWidth: Int(width),
                            targetHeight: Int(height),
                            format: format,
                            type: type,
                            isWebGL2: true
                        )
                    else {
                        gl.recordError(WebGLConstants.invalidValue)
                        return .undefined
                    }
                    gl.pixelStore.withTightUnpack(isWebGL2: true, backend: gl.backend) {
                        converted.bytes.withUnsafeBytes { raw in
                            gl.backend.texImage3D(
                                target: target,
                                level: level,
                                internalFormat: internalFormat,
                                width: width,
                                height: height,
                                depth: depth,
                                border: border,
                                format: format,
                                type: type,
                                data: raw
                            )
                        }
                    }
                } else {
                    let srcOffset = args.count >= 11 ? try Self.intOffsetArg(args, 10, in: realm.context) : 0
                    try Self.withBufferSourceSlice(
                        pixelsArg,
                        srcOffset: srcOffset,
                        length: 0,
                        in: realm.context,
                        gl: gl
                    ) { rawBytes in
                        if gl.pixelStore.unpackFlipY || gl.pixelStore.unpackPremultiplyAlpha {
                            guard
                                let transformed = gl.pixelStore.transformTypedArrayPixels(
                                    rawBytes,
                                    width: Int(width),
                                    height: Int(height),
                                    depth: Int(depth),
                                    format: format,
                                    type: type,
                                    isWebGL2: true
                                )
                            else {
                                gl.recordError(WebGLConstants.invalidOperation)
                                return
                            }
                            gl.pixelStore.withTightUnpack(isWebGL2: true, backend: gl.backend) {
                                transformed.withUnsafeBytes { raw in
                                    gl.backend.texImage3D(
                                        target: target,
                                        level: level,
                                        internalFormat: internalFormat,
                                        width: width,
                                        height: height,
                                        depth: depth,
                                        border: border,
                                        format: format,
                                        type: type,
                                        data: raw
                                    )
                                }
                            }
                        } else {
                            gl.backend.texImage3D(
                                target: target,
                                level: level,
                                internalFormat: internalFormat,
                                width: width,
                                height: height,
                                depth: depth,
                                border: border,
                                format: format,
                                type: type,
                                data: rawBytes
                            )
                        }
                    }
                }
            }
            return .undefined
        }

        api.method("texSubImage3D", length: 11) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 11 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let level = try Self.int32Arg(args, 1, in: realm.context)
            let xoffset = try Self.int32Arg(args, 2, in: realm.context)
            let yoffset = try Self.int32Arg(args, 3, in: realm.context)
            let zoffset = try Self.int32Arg(args, 4, in: realm.context)
            let width = try Self.int32Arg(args, 5, in: realm.context)
            let height = try Self.int32Arg(args, 6, in: realm.context)
            let depth = try Self.int32Arg(args, 7, in: realm.context)
            let format = try Self.uint32Arg(args, 8, in: realm.context)
            let type = try Self.uint32Arg(args, 9, in: realm.context)
            let pixelsArg = args[10]

            if case .number = pixelsArg {
                gl.backend.texSubImage3DPBO(
                    target: target,
                    level: level,
                    xoffset: xoffset,
                    yoffset: yoffset,
                    zoffset: zoffset,
                    width: width,
                    height: height,
                    depth: depth,
                    format: format,
                    type: type,
                    offset: try Self.intOffsetArg(args, 10, in: realm.context)
                )
            } else if let source = try WebGLPixelStore.extractDOMSource(pixelsArg, realm: realm) {
                guard
                    let converted = gl.pixelStore.convertDOMSource(
                        source,
                        targetWidth: Int(width),
                        targetHeight: Int(height),
                        format: format,
                        type: type,
                        isWebGL2: true
                    )
                else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return .undefined
                }
                gl.pixelStore.withTightUnpack(isWebGL2: true, backend: gl.backend) {
                    converted.bytes.withUnsafeBytes { raw in
                        gl.backend.texSubImage3D(
                            target: target,
                            level: level,
                            xoffset: xoffset,
                            yoffset: yoffset,
                            zoffset: zoffset,
                            width: width,
                            height: height,
                            depth: depth,
                            format: format,
                            type: type,
                            data: raw
                        )
                    }
                }
            } else {
                let srcOffset = args.count >= 12 ? try Self.intOffsetArg(args, 11, in: realm.context) : 0
                try Self.withBufferSourceSlice(
                    pixelsArg,
                    srcOffset: srcOffset,
                    length: 0,
                    in: realm.context,
                    gl: gl
                ) { rawBytes in
                    if gl.pixelStore.unpackFlipY || gl.pixelStore.unpackPremultiplyAlpha {
                        guard
                            let transformed = gl.pixelStore.transformTypedArrayPixels(
                                rawBytes,
                                width: Int(width),
                                height: Int(height),
                                depth: Int(depth),
                                format: format,
                                type: type,
                                isWebGL2: true
                            )
                        else {
                            gl.recordError(WebGLConstants.invalidOperation)
                            return
                        }
                        gl.pixelStore.withTightUnpack(isWebGL2: true, backend: gl.backend) {
                            transformed.withUnsafeBytes { raw in
                                gl.backend.texSubImage3D(
                                    target: target,
                                    level: level,
                                    xoffset: xoffset,
                                    yoffset: yoffset,
                                    zoffset: zoffset,
                                    width: width,
                                    height: height,
                                    depth: depth,
                                    format: format,
                                    type: type,
                                    data: raw
                                )
                            }
                        }
                    } else {
                        gl.backend.texSubImage3D(
                            target: target,
                            level: level,
                            xoffset: xoffset,
                            yoffset: yoffset,
                            zoffset: zoffset,
                            width: width,
                            height: height,
                            depth: depth,
                            format: format,
                            type: type,
                            data: rawBytes
                        )
                    }
                }
            }
            return .undefined
        }

        api.method("copyTexSubImage3D", length: 9) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 9 else { return .undefined }
            gl.backend.copyTexSubImage3D(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                level: try Self.int32Arg(args, 1, in: realm.context),
                xoffset: try Self.int32Arg(args, 2, in: realm.context),
                yoffset: try Self.int32Arg(args, 3, in: realm.context),
                zoffset: try Self.int32Arg(args, 4, in: realm.context),
                x: try Self.int32Arg(args, 5, in: realm.context),
                y: try Self.int32Arg(args, 6, in: realm.context),
                width: try Self.int32Arg(args, 7, in: realm.context),
                height: try Self.int32Arg(args, 8, in: realm.context)
            )
            return .undefined
        }

        api.method("compressedTexImage3D", length: 8) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 8 else { return .undefined }
            let srcOffset = args.count >= 9 ? try Self.intOffsetArg(args, 8, in: realm.context) : 0
            let srcLength = args.count >= 10 ? try Self.intOffsetArg(args, 9, in: realm.context) : 0
            try Self.withBufferSourceSlice(
                args[7],
                srcOffset: srcOffset,
                length: srcLength,
                in: realm.context,
                gl: gl
            ) { raw in
                gl.backend.compressedTexImage3D(
                    target: (try? Self.uint32Arg(args, 0, in: realm.context)) ?? 0,
                    level: (try? Self.int32Arg(args, 1, in: realm.context)) ?? 0,
                    internalFormat: (try? Self.uint32Arg(args, 2, in: realm.context)) ?? 0,
                    width: (try? Self.int32Arg(args, 3, in: realm.context)) ?? 0,
                    height: (try? Self.int32Arg(args, 4, in: realm.context)) ?? 0,
                    depth: (try? Self.int32Arg(args, 5, in: realm.context)) ?? 0,
                    border: (try? Self.int32Arg(args, 6, in: realm.context)) ?? 0,
                    data: raw
                )
            }
            return .undefined
        }

        api.method("compressedTexSubImage3D", length: 10) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 10 else { return .undefined }
            let srcOffset = args.count >= 11 ? try Self.intOffsetArg(args, 10, in: realm.context) : 0
            let srcLength = args.count >= 12 ? try Self.intOffsetArg(args, 11, in: realm.context) : 0
            try Self.withBufferSourceSlice(
                args[9],
                srcOffset: srcOffset,
                length: srcLength,
                in: realm.context,
                gl: gl
            ) { raw in
                gl.backend.compressedTexSubImage3D(
                    target: (try? Self.uint32Arg(args, 0, in: realm.context)) ?? 0,
                    level: (try? Self.int32Arg(args, 1, in: realm.context)) ?? 0,
                    xoffset: (try? Self.int32Arg(args, 2, in: realm.context)) ?? 0,
                    yoffset: (try? Self.int32Arg(args, 3, in: realm.context)) ?? 0,
                    zoffset: (try? Self.int32Arg(args, 4, in: realm.context)) ?? 0,
                    width: (try? Self.int32Arg(args, 5, in: realm.context)) ?? 0,
                    height: (try? Self.int32Arg(args, 6, in: realm.context)) ?? 0,
                    depth: (try? Self.int32Arg(args, 7, in: realm.context)) ?? 0,
                    format: (try? Self.uint32Arg(args, 8, in: realm.context)) ?? 0,
                    data: raw
                )
            }
            return .undefined
        }

        // Samplers
        api.method("createSampler", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createSampler()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.sampler)
            obj.hostState = WebGLSamplerState(handle: handle, context: gl)
            return .object(obj)
        }
        api.method("deleteSampler", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLSamplerState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                for (unit, bound) in gl.boundSamplers where bound === obj {
                    gl.boundSamplers.removeValue(forKey: unit)
                }
                gl.backend.deleteSampler(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }
        api.method("isSampler", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let state = Self.requireSampler(args.first, gl: gl), !state.deleted
            else {
                return .boolean(false)
            }
            return .boolean(gl.backend.isSampler(state.handle))
        }
        api.method("bindSampler", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            let unit = try Self.uint32Arg(args, 0, in: realm.context)
            switch args[1] {
            case .null, .undefined:
                gl.boundSamplers.removeValue(forKey: unit)
                gl.backend.bindSampler(unit: unit, sampler: 0)
            case .object(let obj):
                guard let state = obj.hostState as? WebGLSamplerState, state.context === gl, !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                gl.boundSamplers[unit] = obj
                gl.backend.bindSampler(unit: unit, sampler: state.handle)
            default:
                gl.recordError(WebGLConstants.invalidOperation)
            }
            return .undefined
        }
        api.method("samplerParameteri", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let state = Self.requireSampler(args[0], gl: gl)
            else { return .undefined }
            gl.backend.samplerParameteri(
                state.handle,
                pname: try Self.uint32Arg(args, 1, in: realm.context),
                param: try Self.int32Arg(args, 2, in: realm.context)
            )
            return .undefined
        }
        api.method("samplerParameterf", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let state = Self.requireSampler(args[0], gl: gl)
            else { return .undefined }
            gl.backend.samplerParameterf(
                state.handle,
                pname: try Self.uint32Arg(args, 1, in: realm.context),
                param: try Self.floatArg(args, 2, in: realm.context)
            )
            return .undefined
        }
        api.method("getSamplerParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let state = Self.requireSampler(args[0], gl: gl)
            else { return .null }
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            if pname == WebGLConstants.textureMinLod || pname == WebGLConstants.textureMaxLod
                || pname == WebGLConstants.textureMaxAnisotropyEXT
            {
                return .number(Double(gl.backend.getSamplerParameterFloat(state.handle, pname: pname)))
            }
            return .number(Double(gl.backend.getSamplerParameterInt(state.handle, pname: pname)))
        }

        // Framebuffer / Renderbuffer WebGL 2 ops
        api.method("framebufferTextureLayer", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let attachment = try Self.uint32Arg(args, 1, in: realm.context)
            let level = try Self.int32Arg(args, 3, in: realm.context)
            let layer = try Self.int32Arg(args, 4, in: realm.context)
            let texHandle: UInt32
            let texObj: JSObject?
            switch args[2] {
            case .null, .undefined:
                texHandle = 0
                texObj = nil
            case .object(let obj):
                guard let state = obj.hostState as? WebGLTextureState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                texHandle = state.handle
                texObj = obj
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            let fboHandle =
                (target == WebGLConstants.readFramebuffer)
                ? gl.boundReadFramebufferHandle : gl.boundDrawFramebufferHandle
            if fboHandle != 0 {
                var map = gl.framebufferAttachments[fboHandle] ?? [:]
                map[attachment] = texObj
                gl.framebufferAttachments[fboHandle] = map
            }
            gl.backend.framebufferTextureLayer(
                target: target,
                attachment: attachment,
                texture: texHandle,
                level: level,
                layer: layer
            )
            return .undefined
        }

        api.method("renderbufferStorageMultisample", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            gl.backend.renderbufferStorageMultisample(
                target: try Self.uint32Arg(args, 0, in: realm.context),
                samples: try Self.int32Arg(args, 1, in: realm.context),
                internalFormat: try Self.uint32Arg(args, 2, in: realm.context),
                width: try Self.int32Arg(args, 3, in: realm.context),
                height: try Self.int32Arg(args, 4, in: realm.context)
            )
            return .undefined
        }

        api.method("drawBuffers", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            var buffers: [UInt32] = []
            let ok = try realm.context.forEachIterable(first) { item in
                buffers.append(UInt32(bitPattern: try realm.context.int32(item)))
            }
            guard ok else { throw JSError.type("drawBuffers requires an iterable sequence") }
            gl.backend.drawBuffers(buffers)
            return .undefined
        }

        api.method("readBuffer", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.readBuffer(try Self.uint32Arg(args, 0, in: realm.context))
            return .undefined
        }

        api.method("blitFramebuffer", length: 10) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 10 else { return .undefined }
            gl.backend.blitFramebuffer(
                srcX0: try Self.int32Arg(args, 0, in: realm.context),
                srcY0: try Self.int32Arg(args, 1, in: realm.context),
                srcX1: try Self.int32Arg(args, 2, in: realm.context),
                srcY1: try Self.int32Arg(args, 3, in: realm.context),
                dstX0: try Self.int32Arg(args, 4, in: realm.context),
                dstY0: try Self.int32Arg(args, 5, in: realm.context),
                dstX1: try Self.int32Arg(args, 6, in: realm.context),
                dstY1: try Self.int32Arg(args, 7, in: realm.context),
                mask: try Self.uint32Arg(args, 8, in: realm.context),
                filter: try Self.uint32Arg(args, 9, in: realm.context)
            )
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("invalidateFramebuffer", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            var attachments: [UInt32] = []
            _ = try realm.context.forEachIterable(args[1]) { item in
                attachments.append(UInt32(bitPattern: try realm.context.int32(item)))
            }
            gl.backend.invalidateFramebuffer(target, attachments: attachments)
            return .undefined
        }

        api.method("invalidateSubFramebuffer", length: 6) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 6 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            var attachments: [UInt32] = []
            _ = try realm.context.forEachIterable(args[1]) { item in
                attachments.append(UInt32(bitPattern: try realm.context.int32(item)))
            }
            gl.backend.invalidateSubFramebuffer(
                target,
                attachments: attachments,
                x: try Self.int32Arg(args, 2, in: realm.context),
                y: try Self.int32Arg(args, 3, in: realm.context),
                width: try Self.int32Arg(args, 4, in: realm.context),
                height: try Self.int32Arg(args, 5, in: realm.context)
            )
            return .undefined
        }

        api.method("getInternalformatParameter", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .null }
            let maxSamples = gl.backend.getInteger(WebGLConstants.maxSamples)
            var samples: [Int32] = []
            var s = maxSamples
            while s >= 2 {
                samples.append(s)
                s /= 2
            }
            return try Self.makeInt32Array(samples, in: realm.context)
        }

        // ClearBuffer & Instanced / Range Draw ops
        api.method("clearBufferfv", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let buffer = try Self.uint32Arg(args, 0, in: realm.context)
            let drawBuffer = try Self.int32Arg(args, 1, in: realm.context)
            let srcOffset = args.count >= 4 ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
            let ok = try Self.withFloatSequence(
                args[2],
                srcOffset: srcOffset,
                srcLength: 0,
                in: realm.context,
                gl: gl
            ) { vals in
                gl.backend.clearBufferfv(buffer, drawBuffer: drawBuffer, values: vals)
            }
            if ok { gl.didMutateDrawFramebuffer() }
            return .undefined
        }

        api.method("clearBufferiv", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let buffer = try Self.uint32Arg(args, 0, in: realm.context)
            let drawBuffer = try Self.int32Arg(args, 1, in: realm.context)
            let srcOffset = args.count >= 4 ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
            let ok = try Self.withInt32Sequence(
                args[2],
                srcOffset: srcOffset,
                srcLength: 0,
                in: realm.context,
                gl: gl
            ) { vals in
                gl.backend.clearBufferiv(buffer, drawBuffer: drawBuffer, values: vals)
            }
            if ok { gl.didMutateDrawFramebuffer() }
            return .undefined
        }

        api.method("clearBufferuiv", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3 else { return .undefined }
            let buffer = try Self.uint32Arg(args, 0, in: realm.context)
            let drawBuffer = try Self.int32Arg(args, 1, in: realm.context)
            let srcOffset = args.count >= 4 ? try Self.intOffsetArg(args, 3, in: realm.context) : 0
            let ok = try Self.withUint32Sequence(
                args[2],
                srcOffset: srcOffset,
                srcLength: 0,
                in: realm.context,
                gl: gl
            ) { vals in
                gl.backend.clearBufferuiv(buffer, drawBuffer: drawBuffer, values: vals)
            }
            if ok { gl.didMutateDrawFramebuffer() }
            return .undefined
        }

        api.method("clearBufferfi", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 4 else { return .undefined }
            gl.backend.clearBufferfi(
                try Self.uint32Arg(args, 0, in: realm.context),
                drawBuffer: try Self.int32Arg(args, 1, in: realm.context),
                depth: try Self.floatArg(args, 2, in: realm.context),
                stencil: try Self.int32Arg(args, 3, in: realm.context)
            )
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("drawArraysInstanced", length: 4) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 4 else { return .undefined }
            let mode = try Self.uint32Arg(args, 0, in: realm.context)
            let first = try Self.int32Arg(args, 1, in: realm.context)
            let count = try Self.int32Arg(args, 2, in: realm.context)
            let instanceCount = try Self.int32Arg(args, 3, in: realm.context)
            guard first >= 0, count >= 0, instanceCount >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.drawArraysInstanced(
                mode: mode,
                first: first,
                count: count,
                instanceCount: instanceCount
            )
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("drawElementsInstanced", length: 5) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 5 else { return .undefined }
            let mode = try Self.uint32Arg(args, 0, in: realm.context)
            let count = try Self.int32Arg(args, 1, in: realm.context)
            let type = try Self.uint32Arg(args, 2, in: realm.context)
            let offset = try Self.intOffsetArg(args, 3, in: realm.context)
            let instanceCount = try Self.int32Arg(args, 4, in: realm.context)
            guard count >= 0, offset >= 0, instanceCount >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.drawElementsInstanced(
                mode: mode,
                count: count,
                type: type,
                offset: offset,
                instanceCount: instanceCount
            )
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        api.method("drawRangeElements", length: 6) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 6 else { return .undefined }
            let mode = try Self.uint32Arg(args, 0, in: realm.context)
            let start = try Self.uint32Arg(args, 1, in: realm.context)
            let end = try Self.uint32Arg(args, 2, in: realm.context)
            let count = try Self.int32Arg(args, 3, in: realm.context)
            let type = try Self.uint32Arg(args, 4, in: realm.context)
            let offset = try Self.intOffsetArg(args, 5, in: realm.context)
            guard end >= start, count >= 0, offset >= 0 else {
                gl.recordError(WebGLConstants.invalidValue)
                return .undefined
            }
            gl.backend.drawRangeElements(
                mode: mode,
                start: start,
                end: end,
                count: count,
                type: type,
                offset: offset
            )
            gl.didMutateDrawFramebuffer()
            return .undefined
        }

        // Queries
        api.method("createQuery", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createQuery()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.query)
            obj.hostState = WebGLQueryState(handle: handle, context: gl)
            return .object(obj)
        }
        api.method("deleteQuery", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLQueryState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                for (target, active) in gl.activeQueries where active === obj {
                    gl.activeQueries.removeValue(forKey: target)
                }
                gl.backend.deleteQuery(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }
        api.method("isQuery", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let state = Self.requireQuery(args.first, gl: gl),
                !state.deleted, state.everBound
            else { return .boolean(false) }
            return .boolean(gl.backend.isQuery(state.handle))
        }
        api.method("beginQuery", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                case .object(let obj) = args[1],
                let state = obj.hostState as? WebGLQueryState,
                state.context === gl, !state.deleted
            else {
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            state.everBound = true
            gl.activeQueries[target] = obj
            gl.backend.beginQuery(target: target, query: state.handle)
            return .undefined
        }
        api.method("endQuery", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            gl.activeQueries.removeValue(forKey: target)
            gl.backend.endQuery(target: target)
            return .undefined
        }
        api.method("getQuery", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            if pname == WebGLConstants.currentQuery {
                return gl.activeQueries[target].map(JSValue.object) ?? .null
            }
            return .number(Double(gl.backend.getQuery(target: target, pname: pname)))
        }
        api.method("getQueryParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let state = Self.requireQuery(args[0], gl: gl)
            else { return .null }
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            let val = gl.backend.getQueryParameter(state.handle, pname: pname)
            if pname == WebGLConstants.queryResultAvailable {
                return .boolean(val != 0)
            }
            return .number(Double(val))
        }

        // Sync objects
        api.method("fenceSync", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .null }
            let condition = try Self.uint32Arg(args, 0, in: realm.context)
            let flags = try Self.uint32Arg(args, 1, in: realm.context)
            let handle = gl.backend.fenceSync(condition: condition, flags: flags)
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.sync)
            obj.hostState = WebGLSyncState(handle: handle, context: gl)
            return .object(obj)
        }
        api.method("deleteSync", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            default:
                guard let state = Self.requireSync(first, gl: gl) else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                gl.backend.deleteSync(state.handle)
                return .undefined
            }
        }
        api.method("isSync", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let state = Self.requireSync(args.first, gl: gl), !state.deleted else {
                return .boolean(false)
            }
            return .boolean(gl.backend.isSync(state.handle))
        }
        api.method("clientWaitSync", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .number(Double(WebGLConstants.waitFailed)) }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let state = Self.requireSync(args[0], gl: gl)
            else { return .number(Double(WebGLConstants.waitFailed)) }
            let flags = try Self.uint32Arg(args, 1, in: realm.context)
            let timeout = try Self.uint64Arg(args, 2, in: realm.context)
            return .number(Double(gl.backend.clientWaitSync(state.handle, flags: flags, timeout: timeout)))
        }
        api.method("waitSync", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let state = Self.requireSync(args[0], gl: gl)
            else { return .undefined }
            let flags = try Self.uint32Arg(args, 1, in: realm.context)
            let timeout = try Self.uint64Arg(args, 2, in: realm.context)
            gl.backend.waitSync(state.handle, flags: flags, timeout: timeout)
            return .undefined
        }
        api.method("getSyncParameter", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let state = Self.requireSync(args[0], gl: gl)
            else { return .null }
            let pname = try Self.uint32Arg(args, 1, in: realm.context)
            return .number(Double(gl.backend.getSyncParameter(state.handle, pname: pname)))
        }

        // Transform Feedback
        api.method("createTransformFeedback", length: 0) { [weak realm] receiver, _ in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .null }
            let handle = gl.backend.createTransformFeedback()
            guard handle != 0 else { return .null }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.transformFeedback)
            obj.hostState = WebGLTransformFeedbackState(handle: handle, context: gl)
            return .object(obj)
        }
        api.method("deleteTransformFeedback", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let first = args.first else { return .undefined }
            switch first {
            case .null, .undefined: return .undefined
            case .object(let obj):
                guard let state = obj.hostState as? WebGLTransformFeedbackState, state.context === gl else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                guard !state.deleted else { return .undefined }
                state.deleted = true
                if gl.boundTransformFeedback === obj { gl.boundTransformFeedback = nil }
                gl.backend.deleteTransformFeedback(state.handle)
                return .undefined
            default:
                gl.recordError(WebGLConstants.invalidOperation)
                return .undefined
            }
        }
        api.method("isTransformFeedback", length: 1) { receiver, args in
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, let state = Self.requireTransformFeedback(args.first, gl: gl),
                !state.deleted, state.everBound
            else { return .boolean(false) }
            return .boolean(gl.backend.isTransformFeedback(state.handle))
        }
        api.method("bindTransformFeedback", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2 else { return .undefined }
            let target = try Self.uint32Arg(args, 0, in: realm.context)
            switch args[1] {
            case .null, .undefined:
                gl.boundTransformFeedback = nil
                gl.backend.bindTransformFeedback(target: target, transformFeedback: 0)
            case .object(let obj):
                guard let state = obj.hostState as? WebGLTransformFeedbackState, state.context === gl,
                    !state.deleted
                else {
                    gl.recordError(WebGLConstants.invalidOperation)
                    return .undefined
                }
                state.everBound = true
                gl.boundTransformFeedback = obj
                gl.backend.bindTransformFeedback(target: target, transformFeedback: state.handle)
            default:
                gl.recordError(WebGLConstants.invalidOperation)
            }
            return .undefined
        }
        api.method("beginTransformFeedback", length: 1) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost else { return .undefined }
            gl.backend.beginTransformFeedback(
                primitiveMode: try Self.uint32Arg(args, 0, in: realm.context)
            )
            return .undefined
        }
        api.method("endTransformFeedback", length: 0) { receiver, _ in
            let gl = try WebGLContext.fromWebGL2(receiver)
            if !gl.isContextLost { gl.backend.endTransformFeedback() }
            return .undefined
        }
        api.method("pauseTransformFeedback", length: 0) { receiver, _ in
            let gl = try WebGLContext.fromWebGL2(receiver)
            if !gl.isContextLost { gl.backend.pauseTransformFeedback() }
            return .undefined
        }
        api.method("resumeTransformFeedback", length: 0) { receiver, _ in
            let gl = try WebGLContext.fromWebGL2(receiver)
            if !gl.isContextLost { gl.backend.resumeTransformFeedback() }
            return .undefined
        }
        api.method("transformFeedbackVaryings", length: 3) { [weak realm] receiver, args in
            guard let realm else { return .undefined }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 3,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .undefined }
            var varyings: [String] = []
            let ok = try realm.context.forEachIterable(args[1]) { item in
                varyings.append(try realm.context.string(item))
            }
            guard ok else { throw JSError.type("transformFeedbackVaryings requires an array of strings") }
            let bufferMode = try Self.uint32Arg(args, 2, in: realm.context)
            gl.backend.transformFeedbackVaryings(
                program.handle,
                varyings: varyings,
                bufferMode: bufferMode
            )
            return .undefined
        }
        api.method("getTransformFeedbackVarying", length: 2) { [weak realm] receiver, args in
            guard let realm else { return .null }
            let gl = try WebGLContext.fromWebGL2(receiver)
            guard !gl.isContextLost, args.count >= 2,
                let program = Self.requireProgram(args[0], gl: gl)
            else { return .null }
            let index = try Self.uint32Arg(args, 1, in: realm.context)
            guard let info = gl.backend.getTransformFeedbackVarying(program.handle, index: index) else {
                return .null
            }
            let obj = realm.context.makeHostObject(prototype: realm.webgl.types.activeInfo)
            obj.hostState = WebGLActiveInfoState(info)
            return .object(obj)
        }
    }
}
