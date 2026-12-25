import JavaScript

/// Web IDL § DOMException. Obsolete constants remain exposed but have no
/// corresponding exception name.
enum DOMException {
    private static let codes: [(value: Int, constant: String, name: String?)] = [
        (1, "INDEX_SIZE_ERR", "IndexSizeError"),
        (2, "DOMSTRING_SIZE_ERR", nil),
        (3, "HIERARCHY_REQUEST_ERR", "HierarchyRequestError"),
        (4, "WRONG_DOCUMENT_ERR", "WrongDocumentError"),
        (5, "INVALID_CHARACTER_ERR", "InvalidCharacterError"),
        (6, "NO_DATA_ALLOWED_ERR", nil),
        (7, "NO_MODIFICATION_ALLOWED_ERR", "NoModificationAllowedError"),
        (8, "NOT_FOUND_ERR", "NotFoundError"),
        (9, "NOT_SUPPORTED_ERR", "NotSupportedError"),
        (10, "INUSE_ATTRIBUTE_ERR", "InUseAttributeError"),
        (11, "INVALID_STATE_ERR", "InvalidStateError"),
        (12, "SYNTAX_ERR", "SyntaxError"),
        (13, "INVALID_MODIFICATION_ERR", "InvalidModificationError"),
        (14, "NAMESPACE_ERR", "NamespaceError"),
        (15, "INVALID_ACCESS_ERR", "InvalidAccessError"),
        (16, "VALIDATION_ERR", nil),
        (17, "TYPE_MISMATCH_ERR", "TypeMismatchError"),
        (18, "SECURITY_ERR", "SecurityError"),
        (19, "NETWORK_ERR", "NetworkError"),
        (20, "ABORT_ERR", "AbortError"),
        (21, "URL_MISMATCH_ERR", "URLMismatchError"),
        (22, "QUOTA_EXCEEDED_ERR", "QuotaExceededError"),
        (23, "TIMEOUT_ERR", "TimeoutError"),
        (24, "INVALID_NODE_TYPE_ERR", "InvalidNodeTypeError"),
        (25, "DATA_CLONE_ERR", "DataCloneError"),
    ]

    @discardableResult
    static func install(in context: JSContext, publish: Bool = true) -> JSHostExceptionType? {
        let base = context.installHostException(
            "DOMException",
            publish: publish,
            constants: codes.map { ($0.constant, .number(Double($0.value))) },
            attributes: [
                ("name", { .string($0.name) }),
                ("message", { .string($0.message) }),
                (
                    "code",
                    { exception in
                        let code = codes.first { $0.name == exception.name }?.value ?? 0
                        return .number(Double(code))
                    }
                ),
            ]
        ) { arguments, toString in
            let message = try string(arguments.first, default: "", using: toString)
            let name = try string(arguments.dropFirst().first, default: "Error", using: toString)
            return (JSHostException(name, message), [:])
        }
        if publish, let base {
            if case .object(let constructor) = context.globalObject["DOMException"],
                case .object(let prototype) = constructor["prototype"]
            {
                prototype.hostState = TypeBox(base)
            }
            installQuotaError(in: context, inheriting: base)
        }
        return base
    }

    private final class TypeBox {
        let type: JSHostExceptionType
        init(_ type: JSHostExceptionType) { self.type = type }
    }

    static func baseType(in context: JSContext) -> JSHostExceptionType? {
        guard case .object(let constructor) = context.globalObject["DOMException"],
            case .object(let prototype) = constructor["prototype"],
            let box = prototype.hostState as? TypeBox
        else { return nil }
        return box.type
    }

    private static func string(
        _ value: JSValue?,
        default fallback: String,
        using toString: (JSValue) throws -> String
    ) throws -> String {
        guard let value else { return fallback }
        if case .undefined = value { return fallback }
        return try toString(value)
    }

    /// Web IDL allows host operations to omit both amounts. A constructed
    /// error receives the dictionary values after Web IDL conversion.
    private static func installQuotaError(in context: JSContext, inheriting base: JSHostExceptionType) {
        context.installHostException(
            "QuotaExceededError",
            inheriting: base,
            attributes: [("quota", { _ in .null }), ("requested", { _ in .null })]
        ) { [weak context] arguments, toString in
            guard let context else { throw JSError.host("Exception realm is unavailable") }
            let message = try string(arguments.first, default: "", using: toString)
            let exception = JSHostException("QuotaExceededError", message)
            let options = arguments.dropFirst().first ?? .undefined
            switch options {
            case .undefined, .null: return (exception, [:])
            case .object: break
            default: throw JSError.type("Expected QuotaExceededErrorOptions")
            }
            func amount(_ key: String) throws -> Double? {
                let value = try context.property(key, of: options)
                if case .undefined = value { return nil }
                let number = try context.number(value)
                guard number.isFinite else { throw JSError.type("Expected a finite amount") }
                return number
            }
            let quota = try amount("quota")
            let requested = try amount("requested")
            if let quota, quota < 0 { throw JSError.range("Negative quota") }
            if let requested, requested < (quota ?? 0) { throw JSError.range("Invalid requested amount") }
            return (
                exception,
                [
                    "quota": quota.map(JSValue.number) ?? .null,
                    "requested": requested.map(JSValue.number) ?? .null,
                ]
            )
        }
    }
}
