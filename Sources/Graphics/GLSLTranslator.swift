import Foundation

package enum GLSLShaderStage: Sendable, Equatable {
    case vertex
    case fragment
}

package struct GLSLTranslationResult: Sendable, Equatable {
    package let source: String
    package let isES3: Bool

    package init(
        source: String,
        isES3: Bool
    ) {
        self.source = source
        self.isES3 = isES3
    }
}

package enum GLSLTranslationError: Error, Sendable, Equatable {
    case unsupportedVersion(String)
    case unsupportedRequiredExtension(String)
    case invalidShader(String)
}

/// Translates WebGL 1 (GLSL ES 1.00) and WebGL 2 (GLSL ES 3.00) shaders into macOS GLSL 410 Core.
package enum GLSLTranslator {
    package static func translate(
        _ source: String,
        stage: GLSLShaderStage,
        enabledExtensions: Set<String> = []
    ) throws(GLSLTranslationError) -> GLSLTranslationResult {
        let normalized = normalizeLineEndings(source)
        let bytes = Array(normalized.utf8)
        let tokens = try Lexer.tokenize(bytes)

        var translator = Translator(
            bytes: bytes,
            tokens: tokens,
            stage: stage,
            enabledExtensions: enabledExtensions
        )
        return try translator.run()
    }

    private static func normalizeLineEndings(_ source: String) -> String {
        guard source.utf8.contains(0x0D) else {
            return source
        }
        var out: [UInt8] = []
        let utf8 = Array(source.utf8)
        out.reserveCapacity(utf8.count)
        var i = 0
        while i < utf8.count {
            if utf8[i] == 0x0D {
                out.append(0x0A)
                if i + 1 < utf8.count && utf8[i + 1] == 0x0A {
                    i += 1
                }
            } else {
                out.append(utf8[i])
            }
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Lexer

private enum TokenKind: Equatable {
    case whitespace
    case newline
    case lineContinuation
    case lineComment
    case blockComment
    case directive
    case identifier
    case number
    case punctuation
}

private struct Token {
    let kind: TokenKind
    let range: Range<Int>

    var isTrivia: Bool {
        switch kind {
        case .whitespace, .newline, .lineContinuation, .lineComment, .blockComment:
            return true
        default:
            return false
        }
    }
}

private enum Lexer {
    static func tokenize(
        _ bytes: [UInt8],
        allowDirectives: Bool = true
    ) throws(GLSLTranslationError) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(bytes.count / 4)

        var i = 0
        var atLineStart = true
        let count = bytes.count

        while i < count {
            let c = bytes[i]

            if c == 0x0A {
                tokens.append(Token(kind: .newline, range: i..<(i + 1)))
                i += 1
                atLineStart = true
                continue
            }

            if c == 0x5C && i + 1 < count && bytes[i + 1] == 0x0A {
                tokens.append(Token(kind: .lineContinuation, range: i..<(i + 2)))
                i += 2
                continue
            }

            if isHorizontalWhitespace(c) {
                let start = i
                i += 1
                while i < count && isHorizontalWhitespace(bytes[i]) {
                    i += 1
                }
                tokens.append(Token(kind: .whitespace, range: start..<i))
                continue
            }

            if c == 0x2F && i + 1 < count {
                if bytes[i + 1] == 0x2F {
                    let start = i
                    i += 2
                    while i < count {
                        if bytes[i] == 0x5C && i + 1 < count && bytes[i + 1] == 0x0A {
                            i += 2
                            continue
                        }
                        if bytes[i] == 0x0A {
                            break
                        }
                        i += 1
                    }
                    tokens.append(Token(kind: .lineComment, range: start..<i))
                    continue
                }
                if bytes[i + 1] == 0x2A {
                    let start = i
                    i += 2
                    var closed = false
                    while i + 1 < count {
                        if bytes[i] == 0x2A && bytes[i + 1] == 0x2F {
                            i += 2
                            closed = true
                            break
                        }
                        i += 1
                    }
                    if !closed {
                        throw .invalidShader("Unterminated block comment")
                    }
                    tokens.append(Token(kind: .blockComment, range: start..<i))
                    continue
                }
            }

            if allowDirectives && atLineStart && c == 0x23 {
                let start = i
                i += 1
                while i < count {
                    if bytes[i] == 0x5C && i + 1 < count && bytes[i + 1] == 0x0A {
                        i += 2
                        continue
                    }
                    if bytes[i] == 0x2F && i + 1 < count {
                        if bytes[i + 1] == 0x2F {
                            break
                        }
                        if bytes[i + 1] == 0x2A {
                            i += 2
                            var closed = false
                            while i + 1 < count {
                                if bytes[i] == 0x2A && bytes[i + 1] == 0x2F {
                                    i += 2
                                    closed = true
                                    break
                                }
                                i += 1
                            }
                            if !closed {
                                throw .invalidShader("Unterminated block comment in directive")
                            }
                            continue
                        }
                    }
                    if bytes[i] == 0x0A {
                        break
                    }
                    i += 1
                }
                tokens.append(Token(kind: .directive, range: start..<i))
                atLineStart = false
                continue
            }

            if isIdentifierStart(c) {
                let start = i
                i += 1
                while i < count && isIdentifierPart(bytes[i]) {
                    i += 1
                }
                tokens.append(Token(kind: .identifier, range: start..<i))
                atLineStart = false
                continue
            }

            if isDigit(c) || (c == 0x2E && i + 1 < count && isDigit(bytes[i + 1])) {
                let start = i
                i = scanNumber(bytes, from: i)
                tokens.append(Token(kind: .number, range: start..<i))
                atLineStart = false
                continue
            }

            tokens.append(Token(kind: .punctuation, range: i..<(i + 1)))
            i += 1
            atLineStart = false
        }

        return tokens
    }

    private static func scanNumber(
        _ bytes: [UInt8],
        from start: Int
    ) -> Int {
        let count = bytes.count
        var i = start

        if bytes[i] == 0x30 && i + 1 < count && (bytes[i + 1] == 0x78 || bytes[i + 1] == 0x58) {
            i += 2
            while i < count && isHexDigit(bytes[i]) {
                i += 1
            }
            if i < count && (bytes[i] == 0x75 || bytes[i] == 0x55) {
                i += 1
            }
            return i
        }

        var hasDot = false
        var hasExp = false

        while i < count {
            let b = bytes[i]
            if isDigit(b) {
                i += 1
            } else if b == 0x2E && !hasDot && !hasExp {
                hasDot = true
                i += 1
            } else if (b == 0x65 || b == 0x45) && !hasExp {
                hasExp = true
                i += 1
                if i < count && (bytes[i] == 0x2B || bytes[i] == 0x2D) {
                    i += 1
                }
            } else {
                break
            }
        }

        // Consume optional integer or float suffixes (u/U, f/F, lf/LF).
        if i < count {
            let b = bytes[i]
            if b == 0x75 || b == 0x55 || b == 0x66 || b == 0x46 {
                i += 1
            } else if (b == 0x6C || b == 0x4C)
                && i + 1 < count
                && (bytes[i + 1] == 0x66 || bytes[i + 1] == 0x46)
            {
                i += 2
            }
        }

        return i
    }

    static func isHorizontalWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0B || b == 0x0C
    }

    static func isIdentifierStart(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    static func isIdentifierPart(_ b: UInt8) -> Bool {
        isIdentifierStart(b) || isDigit(b)
    }

    static func isDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    static func isHexDigit(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }
}

// MARK: - Translator

private enum PackingHelper: CaseIterable, Hashable {
    case packSnorm2x16
    case unpackSnorm2x16
    case packUnorm2x16
    case unpackUnorm2x16
    case packHalf2x16
    case unpackHalf2x16

    var replacementName: String {
        switch self {
        case .packSnorm2x16: "_webgl_packSnorm2x16"
        case .unpackSnorm2x16: "_webgl_unpackSnorm2x16"
        case .packUnorm2x16: "_webgl_packUnorm2x16"
        case .unpackUnorm2x16: "_webgl_unpackUnorm2x16"
        case .packHalf2x16: "_webgl_packHalf2x16"
        case .unpackHalf2x16: "_webgl_unpackHalf2x16"
        }
    }

    var needsFloatHalfHelpers: Bool {
        self == .packHalf2x16 || self == .unpackHalf2x16
    }

    static func from(identifier: String) -> PackingHelper? {
        switch identifier {
        case "packSnorm2x16": .packSnorm2x16
        case "unpackSnorm2x16": .unpackSnorm2x16
        case "packUnorm2x16": .packUnorm2x16
        case "unpackUnorm2x16": .unpackUnorm2x16
        case "packHalf2x16": .packHalf2x16
        case "unpackHalf2x16": .unpackHalf2x16
        default: nil
        }
    }

    var definition: String {
        switch self {
        case .packUnorm2x16:
            return """
                uint _webgl_packUnorm2x16(vec2 v) {
                    uvec2 u = uvec2(round(clamp(v, 0.0, 1.0) * 65535.0));
                    return (u.x & 0xFFFFu) | ((u.y & 0xFFFFu) << 16u);
                }
                """
        case .unpackUnorm2x16:
            return """
                vec2 _webgl_unpackUnorm2x16(uint p) {
                    return vec2(float(p & 0xFFFFu), float(p >> 16u)) / 65535.0;
                }
                """
        case .packSnorm2x16:
            return """
                uint _webgl_packSnorm2x16(vec2 v) {
                    ivec2 i = ivec2(round(clamp(v, -1.0, 1.0) * 32767.0));
                    return (uint(i.x) & 0xFFFFu) | ((uint(i.y) & 0xFFFFu) << 16u);
                }
                """
        case .unpackSnorm2x16:
            return """
                vec2 _webgl_unpackSnorm2x16(uint p) {
                    int lo = int(p & 0xFFFFu);
                    int hi = int(p >> 16u);
                    lo -= (lo & 0x8000) << 1;
                    hi -= (hi & 0x8000) << 1;
                    return clamp(vec2(float(lo), float(hi)) / 32767.0, -1.0, 1.0);
                }
                """
        case .packHalf2x16:
            return """
                uint _webgl_packHalf2x16(vec2 v) {
                    return _webgl_floatToHalf(v.x) | (_webgl_floatToHalf(v.y) << 16u);
                }
                """
        case .unpackHalf2x16:
            return """
                vec2 _webgl_unpackHalf2x16(uint p) {
                    return vec2(_webgl_halfToFloat(p & 0xFFFFu), _webgl_halfToFloat(p >> 16u));
                }
                """
        }
    }
}

private let floatToHalfHelper = """
    uint _webgl_floatToHalf(float x) {
        uint f = floatBitsToUint(x);
        uint sign = (f >> 16u) & 0x8000u;
        uint exp = (f >> 23u) & 0xFFu;
        uint mant = f & 0x007FFFFFu;
        if (exp == 0xFFu) {
            return sign | ((mant != 0u) ? 0x7E00u : 0x7C00u);
        }
        int newExp = int(exp) - 127 + 15;
        if (newExp >= 31) {
            return sign | 0x7C00u;
        }
        if (newExp <= 0) {
            if (newExp < -10) {
                return sign;
            }
            mant |= 0x00800000u;
            uint shift = uint(14 - newExp);
            uint halfMant = mant >> shift;
            uint rem = mant & ((1u << shift) - 1u);
            uint halfway = 1u << (shift - 1u);
            if (rem > halfway || (rem == halfway && (halfMant & 1u) != 0u)) {
                halfMant += 1u;
            }
            return sign | halfMant;
        }
        uint halfMant = mant >> 13u;
        uint rem = mant & 0x1FFFu;
        if (rem > 0x1000u || (rem == 0x1000u && (halfMant & 1u) != 0u)) {
            halfMant += 1u;
            if (halfMant >= 0x0400u) {
                halfMant = 0u;
                newExp += 1;
                if (newExp >= 31) {
                    return sign | 0x7C00u;
                }
            }
        }
        return sign | (uint(newExp) << 10u) | halfMant;
    }
    """

private let halfToFloatHelper = """
    float _webgl_halfToFloat(uint h) {
        uint sign = (h & 0x8000u) << 16u;
        uint exp = (h >> 10u) & 0x1Fu;
        uint mant = h & 0x03FFu;
        if (exp == 0u) {
            if (mant == 0u) {
                return uintBitsToFloat(sign);
            }
            int fExp = 113;
            while ((mant & 0x0400u) == 0u) {
                mant <<= 1u;
                fExp -= 1;
            }
            mant &= 0x03FFu;
            return uintBitsToFloat(sign | (uint(fExp) << 23u) | (mant << 13u));
        }
        if (exp == 31u) {
            return uintBitsToFloat(sign | 0x7F800000u | (mant << 13u));
        }
        return uintBitsToFloat(sign | ((exp + 112u) << 23u) | (mant << 13u));
    }
    """

private struct Translator {
    private static let coreIn410Extensions: Set<String> = [
        "GL_OES_standard_derivatives",
        "GL_EXT_shader_texture_lod",
        "GL_EXT_frag_depth",
        "GL_EXT_draw_buffers",
        "GL_OES_texture_3D",
        "GL_NV_shadow_samplers_cube",
        "all",
    ]

    private static let precisionQualifiers: Set<String> = ["lowp", "mediump", "highp"]

    private static let legacyTextureRenames: [String: String] = [
        "texture2D": "texture",
        "textureCube": "texture",
        "texture2DProj": "textureProj",
        "texture2DLod": "textureLod",
        "texture2DLodEXT": "textureLod",
        "textureCubeLod": "textureLod",
        "textureCubeLodEXT": "textureLod",
        "texture2DProjLod": "textureProjLod",
        "texture2DProjLodEXT": "textureProjLod",
        "texture2DGradEXT": "textureGrad",
        "textureCubeGradEXT": "textureGrad",
        "texture3D": "texture",
        "texture3DProj": "textureProj",
        "texture3DLod": "textureLod",
        "texture3DProjLod": "textureProjLod",
    ]

    private static let legacyFragmentTextureRenames: [String: String] = [
        "shadow2DEXT": "texture",
        "shadow2DProjEXT": "textureProj",
    ]

    let bytes: [UInt8]
    let tokens: [Token]
    let stage: GLSLShaderStage
    let enabledExtensions: Set<String>

    var isES3 = false
    var usedFragColor = false
    var usedFragData = false
    var usedGLES = false
    var usedFragmentPrecisionHigh = false
    var usedPackingHelpers: Set<PackingHelper> = []

    mutating func run() throws(GLSLTranslationError) -> GLSLTranslationResult {
        var leadingOutput = ""
        var bodyStartIndex = 0
        var bodyStartLine = 1
        var hasVersionDirective = false

        // Skip leading whitespace and comments to inspect the first directive.
        var firstSignificant = 0
        while firstSignificant < tokens.count && tokens[firstSignificant].isTrivia {
            firstSignificant += 1
        }

        if firstSignificant < tokens.count && tokens[firstSignificant].kind == .directive {
            let directiveText = text(of: tokens[firstSignificant])
            if let (name, rest) = parseDirective(directiveText), name == "version" {
                isES3 = try parseVersionArguments(rest)
                hasVersionDirective = true
                for idx in 0..<firstSignificant {
                    let tok = tokens[idx]
                    leadingOutput.append(text(of: tok))
                    bodyStartLine += countNewlines(in: tok.range)
                }
                bodyStartLine += countNewlines(in: tokens[firstSignificant].range)
                bodyStartIndex = firstSignificant + 1
            }
        }

        let bodyOutput = try rewriteTokenStream(
            bytes: bytes,
            tokens: tokens,
            startIndex: bodyStartIndex,
            allowDirectives: true,
            excludedIdentifiers: []
        )

        var output = ""
        if hasVersionDirective {
            output.append(leadingOutput)
        }
        output.append("#version 410 core\n")
        // Desktop GLSL 4.10 forbids #define of names starting with GL_, so alias ES predefined macros.
        if usedGLES {
            output.append("#define webgl_GL_ES 1\n")
        }
        if usedFragmentPrecisionHigh {
            output.append("#define webgl_GL_FRAGMENT_PRECISION_HIGH 1\n")
        }

        if !isES3 && stage == .fragment {
            if usedFragColor && usedFragData {
                output.append("out vec4 _webgl_fragColor;\n")
                output.append("out vec4 _webgl_fragData[8];\n")
            } else if usedFragColor {
                output.append("layout(location = 0) out vec4 _webgl_fragColor;\n")
            } else if usedFragData {
                output.append("layout(location = 0) out vec4 _webgl_fragData[8];\n")
            }
        }

        if isES3 && !usedPackingHelpers.isEmpty {
            if usedPackingHelpers.contains(.packHalf2x16) {
                output.append(floatToHalfHelper)
                output.append("\n")
            }
            if usedPackingHelpers.contains(.unpackHalf2x16) {
                output.append(halfToFloatHelper)
                output.append("\n")
            }
            for helper in PackingHelper.allCases where usedPackingHelpers.contains(helper) {
                output.append(helper.definition)
                output.append("\n")
            }
        }

        // Align GLSL compiler diagnostics with original shader line numbers.
        if !bodyOutput.isEmpty {
            output.append("#line \(bodyStartLine)\n")
            output.append(bodyOutput)
        }

        return GLSLTranslationResult(source: output, isES3: isES3)
    }

    private mutating func rewriteTokenStream(
        bytes sourceBytes: [UInt8],
        tokens sourceTokens: [Token],
        startIndex: Int,
        allowDirectives: Bool,
        excludedIdentifiers: Set<String>
    ) throws(GLSLTranslationError) -> String {
        var output = ""
        output.reserveCapacity(sourceBytes.count + 64)

        var i = startIndex
        var prevSignificantIsDot = false

        while i < sourceTokens.count {
            let token = sourceTokens[i]

            if token.kind == .directive && allowDirectives {
                let directiveText = text(of: token, in: sourceBytes)
                output.append(try rewriteDirective(directiveText))
                i += 1
                prevSignificantIsDot = false
                continue
            }

            if token.kind == .identifier {
                let ident = text(of: token, in: sourceBytes)

                // Strip standalone `precision <lowp|mediump|highp> <type>;` statements.
                if ident == "precision" && !prevSignificantIsDot && !excludedIdentifiers.contains(ident) {
                    if let endIndex = matchPrecisionStatement(
                        bytes: sourceBytes,
                        tokens: sourceTokens,
                        from: i
                    ) {
                        // Preserve comments and newlines within the removed statement so line count stays aligned.
                        for j in (i + 1)..<endIndex {
                            let inner = sourceTokens[j]
                            if inner.kind == .newline || inner.kind == .lineComment
                                || inner.kind == .blockComment
                            {
                                output.append(text(of: inner, in: sourceBytes))
                            }
                        }
                        i = endIndex + 1
                        prevSignificantIsDot = false
                        continue
                    }
                }

                // Strip inline precision qualifiers (`lowp`, `mediump`, `highp`).
                if Self.precisionQualifiers.contains(ident) && !prevSignificantIsDot
                    && !excludedIdentifiers.contains(ident)
                {
                    i += 1
                    if i < sourceTokens.count && sourceTokens[i].kind == .whitespace {
                        i += 1
                    }
                    continue
                }

                if !prevSignificantIsDot && !excludedIdentifiers.contains(ident) {
                    output.append(rewriteIdentifier(ident))
                } else {
                    output.append(ident)
                }
                i += 1
                prevSignificantIsDot = false
                continue
            }

            if token.kind == .punctuation {
                let slice = text(of: token, in: sourceBytes)
                output.append(slice)
                prevSignificantIsDot = (slice == ".")
                i += 1
                continue
            }

            if token.kind == .number {
                output.append(text(of: token, in: sourceBytes))
                prevSignificantIsDot = false
                i += 1
                continue
            }

            // Preserve whitespace, newlines, line continuations, and comments.
            output.append(text(of: token, in: sourceBytes))
            i += 1
        }

        return output
    }

    private mutating func rewriteIdentifier(_ ident: String) -> String {
        if ident == "GL_ES" {
            usedGLES = true
            return "webgl_GL_ES"
        }
        if ident == "GL_FRAGMENT_PRECISION_HIGH" {
            usedFragmentPrecisionHigh = true
            return "webgl_GL_FRAGMENT_PRECISION_HIGH"
        }

        if isES3 {
            if let helper = PackingHelper.from(identifier: ident) {
                usedPackingHelpers.insert(helper)
                return helper.replacementName
            }
            return ident
        }

        // ES 1.00 stage-specific storage qualifiers and outputs.
        switch stage {
        case .vertex:
            if ident == "attribute" { return "in" }
            if ident == "varying" { return "out" }
        case .fragment:
            if ident == "varying" { return "in" }
            if ident == "gl_FragColor" {
                usedFragColor = true
                return "_webgl_fragColor"
            }
            if ident == "gl_FragData" {
                usedFragData = true
                return "_webgl_fragData"
            }
            if ident == "gl_FragDepthEXT" {
                return "gl_FragDepth"
            }
            if let renamed = Self.legacyFragmentTextureRenames[ident] {
                return renamed
            }
        }

        if let renamed = Self.legacyTextureRenames[ident] {
            return renamed
        }

        return ident
    }

    private func matchPrecisionStatement(
        bytes sourceBytes: [UInt8],
        tokens sourceTokens: [Token],
        from start: Int
    ) -> Int? {
        guard let qualIdx = nextSignificantIndex(sourceTokens, after: start),
            sourceTokens[qualIdx].kind == .identifier
        else {
            return nil
        }
        let qual = text(of: sourceTokens[qualIdx], in: sourceBytes)
        guard Self.precisionQualifiers.contains(qual) else {
            return nil
        }
        guard let typeIdx = nextSignificantIndex(sourceTokens, after: qualIdx),
            sourceTokens[typeIdx].kind == .identifier
        else {
            return nil
        }
        guard let semiIdx = nextSignificantIndex(sourceTokens, after: typeIdx),
            sourceTokens[semiIdx].kind == .punctuation,
            sourceBytes[sourceTokens[semiIdx].range.lowerBound] == 0x3B
        else {
            return nil
        }
        return semiIdx
    }

    private func nextSignificantIndex(
        _ sourceTokens: [Token],
        after index: Int
    ) -> Int? {
        var i = index + 1
        while i < sourceTokens.count {
            if !sourceTokens[i].isTrivia {
                return i
            }
            i += 1
        }
        return nil
    }

    private mutating func rewriteDirective(_ raw: String) throws(GLSLTranslationError) -> String {
        guard let (name, rest) = parseDirective(raw) else {
            return raw
        }

        switch name {
        case "version":
            throw .invalidShader("#version directive must appear before any other statements")
        case "extension":
            try validateExtensionDirective(rest)
            return commentOutDirective(raw)
        case "define":
            return try rewriteDefineDirective(raw)
        case "if", "elif", "ifdef", "ifndef":
            return try rewriteConditionalDirective(raw)
        default:
            return raw
        }
    }

    private func parseVersionArguments(_ rest: String) throws(GLSLTranslationError) -> Bool {
        let parts = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if parts == ["100"] {
            return false
        }
        if parts == ["300", "es"] {
            return true
        }
        throw .unsupportedVersion(rest.isEmpty ? "#version" : "#version \(rest)")
    }

    private func validateExtensionDirective(_ rest: String) throws(GLSLTranslationError) {
        guard let colonIdx = rest.firstIndex(of: ":") else {
            throw .invalidShader("Malformed #extension directive: #extension \(rest)")
        }
        let name = rest[..<colonIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        let behavior = rest[rest.index(after: colonIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !behavior.isEmpty else {
            throw .invalidShader("Malformed #extension directive: #extension \(rest)")
        }

        if behavior == "require" {
            if !Self.coreIn410Extensions.contains(name) && !enabledExtensions.contains(name) {
                throw .unsupportedRequiredExtension(name)
            }
        }
    }

    private mutating func rewriteDefineDirective(_ raw: String) throws(GLSLTranslationError) -> String {
        let rawBytes = Array(raw.utf8)
        let count = rawBytes.count
        var i = 0

        // Skip '#' and leading trivia.
        guard i < count && rawBytes[i] == 0x23 else { return raw }
        i += 1
        i = skipDirectiveTrivia(rawBytes, from: i)

        // Skip 'define'.
        let kwStart = i
        while i < count && Lexer.isIdentifierPart(rawBytes[i]) { i += 1 }
        guard String(decoding: rawBytes[kwStart..<i], as: UTF8.self) == "define" else {
            return raw
        }
        i = skipDirectiveTrivia(rawBytes, from: i)

        // Skip macro name.
        guard i < count && Lexer.isIdentifierStart(rawBytes[i]) else { return raw }
        i += 1
        while i < count && Lexer.isIdentifierPart(rawBytes[i]) { i += 1 }

        // If '(' immediately follows macro name, collect parameter names to avoid rewriting them.
        var params: Set<String> = []
        if i < count && rawBytes[i] == 0x28 {
            i += 1
            while i < count && rawBytes[i] != 0x29 {
                if Lexer.isIdentifierStart(rawBytes[i]) {
                    let pStart = i
                    i += 1
                    while i < count && Lexer.isIdentifierPart(rawBytes[i]) { i += 1 }
                    params.insert(String(decoding: rawBytes[pStart..<i], as: UTF8.self))
                } else {
                    i += 1
                }
            }
            if i < count && rawBytes[i] == 0x29 {
                i += 1
            }
        }

        let prefix = String(decoding: rawBytes[0..<i], as: UTF8.self)
        let bodyBytes = Array(rawBytes[i..<count])
        guard !bodyBytes.isEmpty else {
            return raw
        }

        let bodyTokens = try Lexer.tokenize(bodyBytes, allowDirectives: false)
        let rewrittenBody = try rewriteTokenStream(
            bytes: bodyBytes,
            tokens: bodyTokens,
            startIndex: 0,
            allowDirectives: false,
            excludedIdentifiers: params
        )
        return prefix + rewrittenBody
    }

    private mutating func rewriteConditionalDirective(_ raw: String) throws(GLSLTranslationError) -> String {
        let rawBytes = Array(raw.utf8)
        let count = rawBytes.count
        var i = 0

        guard i < count && rawBytes[i] == 0x23 else { return raw }
        i += 1
        i = skipDirectiveTrivia(rawBytes, from: i)
        while i < count && Lexer.isIdentifierPart(rawBytes[i]) { i += 1 }

        let prefix = String(decoding: rawBytes[0..<i], as: UTF8.self)
        let bodyBytes = Array(rawBytes[i..<count])
        guard !bodyBytes.isEmpty else { return raw }

        let bodyTokens = try Lexer.tokenize(bodyBytes, allowDirectives: false)
        var rewritten = ""
        rewritten.reserveCapacity(bodyBytes.count)
        for token in bodyTokens {
            if token.kind == .identifier {
                let ident = text(of: token, in: bodyBytes)
                if ident == "GL_ES" {
                    usedGLES = true
                    rewritten.append("webgl_GL_ES")
                    continue
                }
                if ident == "GL_FRAGMENT_PRECISION_HIGH" {
                    usedFragmentPrecisionHigh = true
                    rewritten.append("webgl_GL_FRAGMENT_PRECISION_HIGH")
                    continue
                }
                rewritten.append(ident)
            } else {
                rewritten.append(text(of: token, in: bodyBytes))
            }
        }
        return prefix + rewritten
    }

    private func commentOutDirective(_ raw: String) -> String {
        raw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "// \($0)" }
            .joined(separator: "\n")
    }

    private func parseDirective(_ raw: String) -> (name: String, rest: String)? {
        let cleaned = stripDirectiveCommentsAndContinuations(raw)
        var s = cleaned[...]
        guard s.first == "#" else { return nil }
        s = s.dropFirst().drop(while: { $0.isWhitespace })
        let name = s.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
        guard !name.isEmpty else { return nil }
        let rest = s.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(name), rest)
    }

    private func stripDirectiveCommentsAndContinuations(_ raw: String) -> String {
        let rawBytes = Array(raw.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(rawBytes.count)
        var i = 0
        let count = rawBytes.count
        while i < count {
            if rawBytes[i] == 0x5C && i + 1 < count && rawBytes[i + 1] == 0x0A {
                out.append(0x20)
                i += 2
                continue
            }
            if rawBytes[i] == 0x2F && i + 1 < count && rawBytes[i + 1] == 0x2A {
                i += 2
                while i + 1 < count && !(rawBytes[i] == 0x2A && rawBytes[i + 1] == 0x2F) {
                    i += 1
                }
                if i + 1 < count {
                    i += 2
                }
                out.append(0x20)
                continue
            }
            if rawBytes[i] == 0x2F && i + 1 < count && rawBytes[i + 1] == 0x2F {
                break
            }
            out.append(rawBytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func skipDirectiveTrivia(
        _ rawBytes: [UInt8],
        from start: Int
    ) -> Int {
        var i = start
        let count = rawBytes.count
        while i < count {
            if Lexer.isHorizontalWhitespace(rawBytes[i]) {
                i += 1
            } else if rawBytes[i] == 0x5C && i + 1 < count && rawBytes[i + 1] == 0x0A {
                i += 2
            } else if rawBytes[i] == 0x2F && i + 1 < count && rawBytes[i + 1] == 0x2A {
                i += 2
                while i + 1 < count && !(rawBytes[i] == 0x2A && rawBytes[i + 1] == 0x2F) {
                    i += 1
                }
                if i + 1 < count { i += 2 }
            } else {
                break
            }
        }
        return i
    }

    private func text(of token: Token) -> String {
        String(decoding: bytes[token.range], as: UTF8.self)
    }

    private func text(
        of token: Token,
        in sourceBytes: [UInt8]
    ) -> String {
        String(decoding: sourceBytes[token.range], as: UTF8.self)
    }

    private func countNewlines(in range: Range<Int>) -> Int {
        var n = 0
        for idx in range where bytes[idx] == 0x0A {
            n += 1
        }
        return n
    }
}
