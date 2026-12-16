import JavaScript

/// Web IDL named exceptions are supplied by the host. Their legacy numeric
/// codes remain observable for APIs that still define one.
enum DOMException {
    private static let codes: [String: Int] = [
        "IndexSizeError": 1,
        "HierarchyRequestError": 3,
        "InvalidCharacterError": 5,
        "NotFoundError": 8,
        "SyntaxError": 12,
    ]

    static func error(_ name: String, _ message: String) -> JSHostException {
        JSHostException(
            name,
            message,
            constructor: "DOMException",
            properties: ["code": .number(Double(codes[name] ?? 0))]
        )
    }

    static func install(in context: JSContext) {
        let prototype = JSObject()
        context.setHostFunction("DOMException") { arguments in
            let object = context.makeHostObject(prototype: prototype)
            let message = arguments.first?.description ?? ""
            let name = arguments.dropFirst().first?.description ?? "Error"
            object.defineAccessor("message", getter: { .string(message) })
            object.defineAccessor("name", getter: { .string(name) })
            object.defineAccessor("code", getter: { .number(Double(codes[name] ?? 0)) })
            return .object(object)
        }
        guard case .object(let constructor) = context.globalObject["DOMException"] else { return }
        prototype.defineAccessor("name", getter: { .string("Error") })
        prototype.defineAccessor("message", getter: { .string("") })
        prototype.defineAccessor("code", getter: { .number(0) })
        prototype.defineAccessor("constructor", getter: { .object(constructor) })
        constructor.defineAccessor("prototype", getter: { .object(prototype) })
    }
}
