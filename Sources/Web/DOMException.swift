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
        context.installHostException(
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
            func string(_ index: Int, default fallback: String) throws -> String {
                guard arguments.indices.contains(index) else { return fallback }
                if case .undefined = arguments[index] { return fallback }
                return try toString(arguments[index])
            }
            let message = try string(0, default: "")
            let name = try string(1, default: "Error")
            return JSHostException(name, message)
        }
    }
}
