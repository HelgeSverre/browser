import DOM
import JavaScript

/// Form entries hold immutable file data for the encoders. Keep the actual
/// File wrappers too, since get(), iterator results and formdata share identity.
final class ScriptFormData: JSReferenceHolder {
    private struct Field {
        let entry: FormEntry
        let value: JSValue

        init(_ entry: FormEntry, in context: JSContext, filePrototype: JSObject, original: JSValue? = nil) {
            self.entry = entry
            if let original {
                value = original
            } else if let file = entry.file {
                let wrapper = context.makeHostObject(prototype: filePrototype)
                wrapper.hostState = file
                value = .object(wrapper)
            } else {
                value = .string(entry.value)
            }
        }
    }

    private var fields: [Field]
    var entries: [FormEntry] { fields.map(\.entry) }

    init(_ entries: [FormEntry], in context: JSContext, filePrototype: JSObject) {
        fields = entries.map { Field($0, in: context, filePrototype: filePrototype) }
    }

    private init(copying source: ScriptFormData) {
        // Both lists report their references independently to the cycle collector.
        fields = source.fields.map { $0 }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        for field in fields { graph.visit(field.value) }
    }

    static func require(_ receiver: JSValue) throws -> ScriptFormData {
        guard case .object(let object) = receiver, let data = object.hostState as? ScriptFormData else {
            throw JSError.type("Expected FormData")
        }
        return data
    }

    private static func field(_ name: String, args: [JSValue], in context: JSContext, filePrototype: JSObject)
        throws -> Field
    {
        if case .object(let object) = args[1], let blob = object.hostState as? ScriptBlob {
            let filename: String?
            switch args.dropFirst(2).first ?? .undefined {
            case .undefined: filename = nil
            case let value: filename = try context.string(value)
            }
            let file = blob.asFile(named: filename)
            return Field(
                FormEntry(name, file: file),
                in: context,
                filePrototype: filePrototype,
                original: blob === file ? args[1] : nil
            )
        }
        guard args.count < 3 else { throw JSError.type("A filename requires a Blob") }
        return Field(FormEntry(name, try context.string(args[1])), in: context, filePrototype: filePrototype)
    }

    static func install(in context: JSContext, filePrototype: JSObject) -> JSObject {
        let interface = context.installHostInterface("FormData", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let bridge = context.hostObjectCache as? ScriptBridge
            let form: Node?
            switch args.first ?? .undefined {
            case .undefined: form = nil
            case let value:
                guard let bridge else { throw JSError.type("Expected a form") }
                form = try bridge.wrappedElement(value, as: .webHTMLFormElement)
            }
            let submitter: Node?
            switch args.dropFirst().first ?? .undefined {
            case .undefined, .null: submitter = nil
            case let value:
                guard let element = try bridge?.wrappedElement(from: value), element.namespace == .html
                else { throw JSError.type("Expected an HTML element") }
                submitter = element
            }
            if let form, let bridge {
                if let submitter {
                    guard submitter.isFormSubmitter else { throw JSError.type("Expected a submit button") }
                    guard submitter.formOwner === form else {
                        throw JSHostException("NotFoundError", "Submitter is not owned by the form")
                    }
                }
                guard let data = try bridge.constructFormData(form, submitter: submitter) else {
                    throw JSHostException("InvalidStateError", "Already constructing form data")
                }
                object.hostState = ScriptFormData(copying: data)
            } else {
                object.hostState = ScriptFormData([], in: context, filePrototype: filePrototype)
            }
        }
        for method in ["append", "set", "delete", "get", "getAll", "has"] {
            let length = method == "append" || method == "set" ? 2 : 1
            interface.method(method, length: length) { [weak context] receiver, args in
                let data = try require(receiver)
                guard let context, args.count >= length else { throw JSError.type("Missing parameter") }
                let name = try context.string(args[0])
                func matches(_ field: Field) -> Bool { field.entry.name.utf8.elementsEqual(name.utf8) }
                switch method {
                case "get": return data.fields.first(where: matches)?.value ?? .null
                case "getAll": return try context.makeArray(data.fields.filter(matches).map(\.value))
                case "has": return .boolean(data.fields.contains(where: matches))
                case "delete": data.fields.removeAll(where: matches)
                default:
                    let item = try field(name, args: args, in: context, filePrototype: filePrototype)
                    if method == "set", let index = data.fields.firstIndex(where: matches) {
                        data.fields.removeAll(where: matches)
                        data.fields.insert(item, at: index)
                    } else {
                        data.fields.append(item)
                    }
                }
                return .undefined
            }
        }
        context.installPairIteration("FormData", on: interface, require: require) { data, index in
            guard data.fields.indices.contains(index) else { return nil }
            let field = data.fields[index]
            return (field.entry.name, field.value)
        }
        return interface.prototype
    }
}

extension Node {
    fileprivate var isFormSubmitter: Bool {
        switch tag {
        case "input": return inputType == "submit" || inputType == "image"
        case "button":
            switch self["type"]?.asciiLowercased {
            case "button", "reset": return false
            case "submit": return true
            default: return self["command"] == nil && self["commandfor"] == nil && parent?.tag != "select"
            }
        default: return false
        }
    }
}
