import JavaScript
import WebAssembly

struct CompileOptions: Sendable, Equatable {
    static let jsStringModuleName = "wasm:js-string"

    var jsStringBuiltins: Bool = false
    var importedStringConstants: String? = nil

    func handles(_ item: WebAssemblyImport) -> Bool {
        if jsStringBuiltins && item.module == Self.jsStringModuleName {
            return true
        }
        if let constantsModule = importedStringConstants, item.module == constantsModule {
            return true
        }
        return false
    }
}

private enum JSStringBuiltin: String {
    case cast
    case test
    case fromCharCodeArray
    case intoCharCodeArray
    case fromCharCode
    case fromCodePoint
    case charCodeAt
    case codePointAt
    case length
    case concat
    case substring
    case equals
    case compare
}

private let nullableExternRef = WebAssemblyValueType.nullable(.external)
private let nonNullExternRef = WebAssemblyValueType.nonNull(.external)

extension WebAssemblyHost {
    func parseCompileOptions(_ value: JSValue?) throws -> CompileOptions {
        guard let value else { return CompileOptions() }
        switch value {
        case .undefined, .null:
            return CompileOptions()
        case .object:
            break
        default:
            throw JSError.type("WebAssembly compile options must be an object")
        }

        var options = CompileOptions()
        let builtinsValue = try context.property("builtins", of: value)
        if case .undefined = builtinsValue {
            // Leave builtins disabled.
        } else {
            for item in try context.iterate(builtinsValue) {
                if try usvString(item) == "js-string" {
                    options.jsStringBuiltins = true
                }
            }
        }

        let constantsValue = try context.property("importedStringConstants", of: value)
        switch constantsValue {
        case .undefined, .null:
            break
        default:
            options.importedStringConstants = try usvString(constantsValue)
        }
        return options
    }

    func validateCompileOptions(
        _ module: WebAssemblyValidatedModule,
        options: CompileOptions
    ) throws {
        guard options.jsStringBuiltins || options.importedStringConstants != nil else { return }
        let declarations = module.declarations
        for item in declarations.imports {
            let matchesJSString = options.jsStringBuiltins && item.module == CompileOptions.jsStringModuleName
            let matchesConstants = options.importedStringConstants == item.module
            if matchesJSString && matchesConstants {
                throw context.hostError(
                    "CompileError",
                    "Import module '\(item.module)' cannot be both a builtin module and importedStringConstants"
                )
            }
            if matchesJSString {
                guard case .function(let typeIndex) = item.descriptor else {
                    throw context.hostError(
                        "CompileError",
                        "Import from '\(CompileOptions.jsStringModuleName)' must be a function"
                    )
                }
                guard let builtin = JSStringBuiltin(rawValue: item.name) else {
                    throw context.hostError(
                        "CompileError",
                        "Unknown builtin '\(item.name)' in '\(CompileOptions.jsStringModuleName)'"
                    )
                }
                guard isValidBuiltinSignature(builtin, typeIndex: typeIndex, declarations: declarations)
                else {
                    throw context.hostError(
                        "CompileError",
                        "Invalid signature for builtin '\(CompileOptions.jsStringModuleName).\(item.name)'"
                    )
                }
            } else if matchesConstants {
                guard case .global(let globalType) = item.descriptor,
                    !globalType.isMutable,
                    globalType.value == nonNullExternRef
                else {
                    throw context.hostError(
                        "CompileError",
                        "Imported string constant '\(item.name)' must be an immutable (ref extern) global"
                    )
                }
            }
        }
    }

    func resolveBuiltinImport(
        _ item: WebAssemblyImport,
        options: CompileOptions,
        in module: WebAssemblyValidatedModule
    ) throws -> WebAssemblyExternal? {
        if options.jsStringBuiltins && item.module == CompileOptions.jsStringModuleName {
            guard case .function(let typeIndex) = item.descriptor,
                let builtin = JSStringBuiltin(rawValue: item.name)
            else {
                throw context.hostError("LinkError", "Invalid js-string builtin import '\(item.name)'")
            }
            return .function(
                makeStringBuiltin(builtin, typeIndex: typeIndex, declarations: module.declarations)
            )
        }
        if let constantsModule = options.importedStringConstants, item.module == constantsModule {
            let global = try WebAssemblyGlobalInstance(
                externalValue(for: JSString(item.name)),
                mutable: false,
                declared: nonNullExternRef
            )
            return .global(global)
        }
        return nil
    }

    private func usvString(_ value: JSValue) throws -> String {
        let jsString = try context.javaScriptString(value)
        if jsString.isWellFormed { return jsString.text }
        return String(decoding: jsString.utf16, as: UTF16.self)
    }

    private func isValidBuiltinSignature(
        _ builtin: JSStringBuiltin,
        typeIndex: UInt32,
        declarations: WebAssemblyDeclarations
    ) -> Bool {
        guard declarations.isCanonicalFunctionType(typeIndex) else { return false }
        let signature = declarations.functionTypes[Int(typeIndex)]
        switch builtin {
        case .cast:
            return signature.parameters == [nullableExternRef]
                && signature.results == [nonNullExternRef]
        case .test:
            return signature.parameters == [nullableExternRef]
                && signature.results == [.i32]
        case .fromCharCodeArray:
            guard signature.parameters.count == 3,
                isNullableMutableI16Array(signature.parameters[0], in: declarations),
                signature.parameters[1] == .i32,
                signature.parameters[2] == .i32,
                signature.results == [nonNullExternRef]
            else { return false }
            return true
        case .intoCharCodeArray:
            guard signature.parameters.count == 3,
                signature.parameters[0] == nullableExternRef,
                isNullableMutableI16Array(signature.parameters[1], in: declarations),
                signature.parameters[2] == .i32,
                signature.results == [.i32]
            else { return false }
            return true
        case .fromCharCode, .fromCodePoint:
            return signature.parameters == [.i32]
                && signature.results == [nonNullExternRef]
        case .charCodeAt, .codePointAt:
            return signature.parameters == [nullableExternRef, .i32]
                && signature.results == [.i32]
        case .length:
            return signature.parameters == [nullableExternRef]
                && signature.results == [.i32]
        case .concat:
            return signature.parameters == [nullableExternRef, nullableExternRef]
                && signature.results == [nonNullExternRef]
        case .substring:
            return signature.parameters == [nullableExternRef, .i32, .i32]
                && signature.results == [nonNullExternRef]
        case .equals, .compare:
            return signature.parameters == [nullableExternRef, nullableExternRef]
                && signature.results == [.i32]
        }
    }

    private func isNullableMutableI16Array(
        _ valueType: WebAssemblyValueType,
        in declarations: WebAssemblyDeclarations
    ) -> Bool {
        guard case .reference(let reference) = valueType,
            reference.isNullable,
            case .indexed(let index) = reference.heapType
        else { return false }
        return declarations.isMutableI16ArrayType(index)
    }

    private func makeStringBuiltin(
        _ builtin: JSStringBuiltin,
        typeIndex: UInt32,
        declarations: WebAssemblyDeclarations
    ) -> WebAssemblyFunction {
        WebAssemblyFunction(typeIndex: typeIndex, declarations: declarations) { [weak self] args in
            guard let self else { throw JSError.host("Realm has been closed") }
            return try executeStringBuiltin(builtin, args: args)
        }
    }

    private func executeStringBuiltin(
        _ builtin: JSStringBuiltin,
        args: [WebAssemblyValue]
    ) throws -> [WebAssemblyValue] {
        switch builtin {
        case .cast:
            let string = try requireString(args[0])
            return [externalValue(for: string)]

        case .test:
            return [.i32(externalString(args[0]) != nil ? 1 : 0)]

        case .fromCharCodeArray:
            guard case .gc(let array?) = args[0] else { throw WebAssemblyTrap.nullReference }
            let start = try unsignedIndex(args[1])
            let end = try unsignedIndex(args[2])
            let units = try array.readCharCodes(start: start, end: end)
            return [externalValue(for: JSString(utf16: units))]

        case .intoCharCodeArray:
            let string = try requireString(args[0])
            guard case .gc(let array?) = args[1] else { throw WebAssemblyTrap.nullReference }
            let start = try unsignedIndex(args[2])
            let units = string.utf16
            try array.writeCharCodes(units, at: start)
            return [.i32(Int32(truncatingIfNeeded: units.count))]

        case .fromCharCode:
            guard case .i32(let raw) = args[0] else { throw WebAssemblyTrap.typeMismatch }
            let unit = UInt16(truncatingIfNeeded: raw)
            return [externalValue(for: JSString(utf16: [unit]))]

        case .fromCodePoint:
            guard case .i32(let raw) = args[0] else { throw WebAssemblyTrap.typeMismatch }
            let codePoint = UInt32(bitPattern: raw)
            guard codePoint <= 0x10FFFF else { throw WebAssemblyTrap.castFailure }
            if codePoint <= 0xFFFF {
                return [externalValue(for: JSString(utf16: [UInt16(codePoint)]))]
            }
            let adjusted = codePoint - 0x10000
            let high = UInt16(0xD800 + (adjusted >> 10))
            let low = UInt16(0xDC00 + (adjusted & 0x3FF))
            return [externalValue(for: JSString(utf16: [high, low]))]

        case .charCodeAt:
            let string = try requireString(args[0])
            let index = try unsignedIndex(args[1])
            let units = string.utf16
            guard index < units.count else { throw WebAssemblyTrap.arrayOutOfBounds }
            return [.i32(Int32(units[index]))]

        case .codePointAt:
            let string = try requireString(args[0])
            let index = try unsignedIndex(args[1])
            let units = string.utf16
            guard index < units.count else { throw WebAssemblyTrap.arrayOutOfBounds }
            let first = units[index]
            if (0xD800...0xDBFF).contains(first), index + 1 < units.count {
                let second = units[index + 1]
                if (0xDC00...0xDFFF).contains(second) {
                    let scalar = 0x10000 + ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00)
                    return [.i32(Int32(bitPattern: scalar))]
                }
            }
            return [.i32(Int32(first))]

        case .length:
            let string = try requireString(args[0])
            return [.i32(Int32(truncatingIfNeeded: string.utf16.count))]

        case .concat:
            let lhs = try requireString(args[0])
            let rhs = try requireString(args[1])
            return [externalValue(for: JSString(utf16: lhs.utf16 + rhs.utf16))]

        case .substring:
            let string = try requireString(args[0])
            let start = try unsignedIndex(args[1])
            let end = try unsignedIndex(args[2])
            let units = string.utf16
            if start > end || start >= units.count {
                return [externalValue(for: JSString(""))]
            }
            let clampedEnd = min(end, units.count)
            return [externalValue(for: JSString(utf16: units[start..<clampedEnd]))]

        case .equals:
            let lhs = try requireOptionalString(args[0])
            let rhs = try requireOptionalString(args[1])
            return [.i32(lhs == rhs ? 1 : 0)]

        case .compare:
            let lhs = try requireString(args[0])
            let rhs = try requireString(args[1])
            if lhs == rhs { return [.i32(0)] }
            return [.i32(lhs.utf16.lexicographicallyPrecedes(rhs.utf16) ? -1 : 1)]
        }
    }

    private func requireString(_ value: WebAssemblyValue) throws -> JSString {
        guard let string = externalString(value) else {
            throw WebAssemblyTrap.castFailure
        }
        return string
    }

    private func requireOptionalString(_ value: WebAssemblyValue) throws -> JSString? {
        if case .external(nil) = value { return nil }
        guard let string = externalString(value) else {
            throw WebAssemblyTrap.castFailure
        }
        return string
    }

    private func unsignedIndex(_ value: WebAssemblyValue) throws -> Int {
        guard case .i32(let raw) = value else { throw WebAssemblyTrap.typeMismatch }
        return Int(UInt32(bitPattern: raw))
    }
}
