import JavaScript

/// Registry and host objects for supported WebGL 1 and WebGL 2 extensions.
final class WebGLExtensionRegistry {
    private static let webgl1Extensions: [String] = [
        "ANGLE_instanced_arrays",
        "EXT_blend_minmax",
        "EXT_color_buffer_half_float",
        "EXT_float_blend",
        "EXT_frag_depth",
        "EXT_shader_texture_lod",
        "EXT_texture_filter_anisotropic",
        "MOZ_EXT_texture_filter_anisotropic",
        "OES_element_index_uint",
        "OES_standard_derivatives",
        "OES_texture_float",
        "OES_texture_float_linear",
        "OES_texture_half_float",
        "OES_texture_half_float_linear",
        "OES_vertex_array_object",
        "WEBGL_debug_renderer_info",
        "WEBGL_depth_texture",
        "WEBGL_draw_buffers",
        "WEBGL_lose_context",
        "WEBKIT_EXT_texture_filter_anisotropic",
    ]

    private static let webgl2Extensions: [String] = [
        "EXT_color_buffer_float",
        "EXT_color_buffer_half_float",
        "EXT_float_blend",
        "EXT_texture_filter_anisotropic",
        "MOZ_EXT_texture_filter_anisotropic",
        "OES_texture_float_linear",
        "WEBGL_debug_renderer_info",
        "WEBGL_lose_context",
        "WEBKIT_EXT_texture_filter_anisotropic",
    ]

    private static let canonicalByLowercaseWebGL1: [String: String] = Dictionary(
        uniqueKeysWithValues: webgl1Extensions.map { ($0.lowercased(), $0) }
    )

    private static let canonicalByLowercaseWebGL2: [String: String] = Dictionary(
        uniqueKeysWithValues: webgl2Extensions.map { ($0.lowercased(), $0) }
    )

    private var cachedObjects: [String: JSObject] = [:]
    private(set) var enabledCanonicalNames: Set<String> = []

    func supportedExtensions(isWebGL2: Bool, glExtensions: Set<String>) -> [String] {
        let base = isWebGL2 ? Self.webgl2Extensions : Self.webgl1Extensions
        let hasAniso = glExtensions.contains("GL_EXT_texture_filter_anisotropic")
        if hasAniso { return base }
        return base.filter { !$0.hasSuffix("EXT_texture_filter_anisotropic") }
    }

    func isEnabled(_ canonicalName: String) -> Bool {
        enabledCanonicalNames.contains(canonicalName)
    }

    var isAnisotropicFilteringEnabled: Bool {
        enabledCanonicalNames.contains("EXT_texture_filter_anisotropic")
            || enabledCanonicalNames.contains("MOZ_EXT_texture_filter_anisotropic")
            || enabledCanonicalNames.contains("WEBKIT_EXT_texture_filter_anisotropic")
    }

    var glslEnabledExtensions: Set<String> {
        var result: Set<String> = []
        if enabledCanonicalNames.contains("OES_standard_derivatives") {
            result.insert("GL_OES_standard_derivatives")
        }
        if enabledCanonicalNames.contains("EXT_shader_texture_lod") {
            result.insert("GL_EXT_shader_texture_lod")
        }
        if enabledCanonicalNames.contains("EXT_frag_depth") {
            result.insert("GL_EXT_frag_depth")
        }
        if enabledCanonicalNames.contains("WEBGL_draw_buffers") {
            result.insert("GL_EXT_draw_buffers")
        }
        return result
    }

    func extensionObject(
        named requested: String,
        for context: WebGLContext,
        realm: CanvasRealm
    ) throws -> JSObject? {
        let table = context.isWebGL2 ? Self.canonicalByLowercaseWebGL2 : Self.canonicalByLowercaseWebGL1
        guard let canonical = table[requested.lowercased()] else { return nil }

        if canonical.hasSuffix("EXT_texture_filter_anisotropic") {
            let glExts = context.backend.getSupportedGLExtensions()
            guard glExts.contains("GL_EXT_texture_filter_anisotropic") else { return nil }
        }

        if let existing = cachedObjects[canonical] {
            return existing
        }

        let object = try makeExtensionObject(canonical: canonical, context: context, realm: realm)
        cachedObjects[canonical] = object
        enabledCanonicalNames.insert(canonical)
        return object
    }

    func visitCached(alongside owner: JSObject, in graph: inout JSReferenceGraph) {
        for ext in cachedObjects.values {
            graph.visitCached(ext, alongside: owner)
        }
    }

    func reset() {
        cachedObjects.removeAll()
        enabledCanonicalNames.removeAll()
    }

    private func makeExtensionObject(
        canonical: String,
        context gl: WebGLContext,
        realm: CanvasRealm
    ) throws -> JSObject {
        let js = realm.context
        let obj = try js.makeObject()

        switch canonical {
        case "OES_vertex_array_object":
            obj.defineConstant(
                "VERTEX_ARRAY_BINDING_OES",
                value: .number(Double(WebGLConstants.vertexArrayBinding))
            )
            js.defineHostMethod("createVertexArrayOES", length: 0, on: obj) { [weak gl, weak realm] _, _ in
                guard let gl, let realm, !gl.isContextLost else { return .null }
                return gl.createVertexArrayObject(in: realm)
            }
            js.defineHostMethod("deleteVertexArrayOES", length: 1, on: obj) { [weak gl] _, args in
                guard let gl, !gl.isContextLost else { return .undefined }
                gl.deleteVertexArrayObject(args.first)
                return .undefined
            }
            js.defineHostMethod("isVertexArrayOES", length: 1, on: obj) { [weak gl] _, args in
                guard let gl, !gl.isContextLost else { return .boolean(false) }
                return .boolean(gl.isVertexArrayObject(args.first))
            }
            js.defineHostMethod("bindVertexArrayOES", length: 1, on: obj) { [weak gl] _, args in
                guard let gl, !gl.isContextLost else { return .undefined }
                gl.bindVertexArrayObject(args.first)
                return .undefined
            }

        case "ANGLE_instanced_arrays":
            obj.defineConstant(
                "VERTEX_ATTRIB_ARRAY_DIVISOR_ANGLE",
                value: .number(Double(WebGLConstants.vertexAttribArrayDivisor))
            )
            js.defineHostMethod("drawArraysInstancedANGLE", length: 4, on: obj) {
                [weak gl, weak realm] _, args in
                guard let gl, let realm, !gl.isContextLost else { return .undefined }
                guard args.count >= 4 else {
                    throw JSError.type("drawArraysInstancedANGLE requires 4 arguments")
                }
                let mode = UInt32(bitPattern: try realm.context.int32(args[0]))
                let first = try realm.context.int32(args[1])
                let count = try realm.context.int32(args[2])
                let primcount = try realm.context.int32(args[3])
                guard first >= 0, count >= 0, primcount >= 0 else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return .undefined
                }
                gl.backend.drawArraysInstanced(
                    mode: mode,
                    first: first,
                    count: count,
                    instanceCount: primcount
                )
                gl.didMutateDrawFramebuffer()
                return .undefined
            }
            js.defineHostMethod("drawElementsInstancedANGLE", length: 5, on: obj) {
                [weak gl, weak realm] _, args in
                guard let gl, let realm, !gl.isContextLost else { return .undefined }
                guard args.count >= 5 else {
                    throw JSError.type("drawElementsInstancedANGLE requires 5 arguments")
                }
                let mode = UInt32(bitPattern: try realm.context.int32(args[0]))
                let count = try realm.context.int32(args[1])
                let type = UInt32(bitPattern: try realm.context.int32(args[2]))
                let offset = Int(try realm.context.number(args[3]).rounded(.towardZero))
                let primcount = try realm.context.int32(args[4])
                guard count >= 0, offset >= 0, primcount >= 0 else {
                    gl.recordError(WebGLConstants.invalidValue)
                    return .undefined
                }
                gl.backend.drawElementsInstanced(
                    mode: mode,
                    count: count,
                    type: type,
                    offset: offset,
                    instanceCount: primcount
                )
                gl.didMutateDrawFramebuffer()
                return .undefined
            }
            js.defineHostMethod("vertexAttribDivisorANGLE", length: 2, on: obj) {
                [weak gl, weak realm] _, args in
                guard let gl, let realm, !gl.isContextLost else { return .undefined }
                guard args.count >= 2 else {
                    throw JSError.type("vertexAttribDivisorANGLE requires 2 arguments")
                }
                let index = UInt32(bitPattern: try realm.context.int32(args[0]))
                let divisor = UInt32(bitPattern: try realm.context.int32(args[1]))
                gl.backend.vertexAttribDivisor(index: index, divisor: divisor)
                return .undefined
            }

        case "EXT_blend_minmax":
            obj.defineConstant("MIN_EXT", value: .number(Double(WebGLConstants.min)))
            obj.defineConstant("MAX_EXT", value: .number(Double(WebGLConstants.max)))

        case "OES_texture_half_float":
            obj.defineConstant("HALF_FLOAT_OES", value: .number(Double(WebGLConstants.halfFloatOES)))

        case "OES_standard_derivatives":
            obj.defineConstant(
                "FRAGMENT_SHADER_DERIVATIVE_HINT_OES",
                value: .number(Double(WebGLConstants.fragmentShaderDerivativeHint))
            )

        case "WEBGL_draw_buffers":
            for i in 0..<16 {
                obj.defineConstant(
                    "COLOR_ATTACHMENT\(i)_WEBGL",
                    value: .number(Double(WebGLConstants.colorAttachment0 + UInt32(i)))
                )
                obj.defineConstant(
                    "DRAW_BUFFER\(i)_WEBGL",
                    value: .number(Double(WebGLConstants.drawBuffer0 + UInt32(i)))
                )
            }
            obj.defineConstant(
                "MAX_COLOR_ATTACHMENTS_WEBGL",
                value: .number(Double(WebGLConstants.maxColorAttachments))
            )
            obj.defineConstant(
                "MAX_DRAW_BUFFERS_WEBGL",
                value: .number(Double(WebGLConstants.maxDrawBuffers))
            )
            js.defineHostMethod("drawBuffersWEBGL", length: 1, on: obj) { [weak gl, weak realm] _, args in
                guard let gl, let realm, !gl.isContextLost else { return .undefined }
                guard let first = args.first else { throw JSError.type("drawBuffersWEBGL requires an array") }
                var buffers: [UInt32] = []
                let ok = try realm.context.forEachIterable(first) { item in
                    buffers.append(UInt32(bitPattern: try realm.context.int32(item)))
                }
                guard ok else { throw JSError.type("drawBuffersWEBGL requires an iterable sequence") }
                gl.backend.drawBuffers(buffers)
                return .undefined
            }

        case "WEBGL_depth_texture":
            obj.defineConstant(
                "UNSIGNED_INT_24_8_WEBGL",
                value: .number(Double(WebGLConstants.unsignedInt248))
            )

        case "EXT_texture_filter_anisotropic",
            "MOZ_EXT_texture_filter_anisotropic",
            "WEBKIT_EXT_texture_filter_anisotropic":
            obj.defineConstant(
                "TEXTURE_MAX_ANISOTROPY_EXT",
                value: .number(Double(WebGLConstants.textureMaxAnisotropyEXT))
            )
            obj.defineConstant(
                "MAX_TEXTURE_MAX_ANISOTROPY_EXT",
                value: .number(Double(WebGLConstants.maxTextureMaxAnisotropyEXT))
            )

        case "EXT_color_buffer_half_float":
            obj.defineConstant("RGBA16F_EXT", value: .number(Double(WebGLConstants.rgba16f)))
            obj.defineConstant("RGB16F_EXT", value: .number(Double(WebGLConstants.rgb16f)))
            obj.defineConstant(
                "FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE_EXT",
                value: .number(Double(WebGLConstants.framebufferAttachmentComponentType))
            )
            obj.defineConstant(
                "UNSIGNED_NORMALIZED_EXT",
                value: .number(Double(WebGLConstants.unsignedNormalized))
            )

        case "WEBGL_debug_renderer_info":
            obj.defineConstant(
                "UNMASKED_VENDOR_WEBGL",
                value: .number(Double(WebGLConstants.unmaskedVendorWebGL))
            )
            obj.defineConstant(
                "UNMASKED_RENDERER_WEBGL",
                value: .number(Double(WebGLConstants.unmaskedRendererWebGL))
            )

        case "WEBGL_lose_context":
            js.defineHostMethod("loseContext", length: 0, on: obj) { [weak gl] _, _ in
                try gl?.loseContext()
                return .undefined
            }
            js.defineHostMethod("restoreContext", length: 0, on: obj) { [weak gl] _, _ in
                try gl?.restoreContext()
                return .undefined
            }

        default:
            // Marker-only extensions (OES_texture_float, OES_texture_float_linear,
            // OES_texture_half_float_linear, OES_element_index_uint, EXT_shader_texture_lod,
            // EXT_frag_depth, EXT_color_buffer_float, EXT_float_blend).
            break
        }

        return obj
    }
}
