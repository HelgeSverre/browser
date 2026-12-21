import DOM
import JavaScript

private final class ScriptXMLSerializer {}

extension ScriptBridge {
    func installXMLSerializer() {
        let interface = context.installHostInterface(WebInterface.webXMLSerializer.rawValue, length: 0) {
            object,
            _ in
            object.hostState = ScriptXMLSerializer()
        }
        interface.method("serializeToString", length: 1) { [weak self] receiver, arguments in
            guard let self,
                case .object(let serializer) = receiver,
                serializer.hostState is ScriptXMLSerializer
            else {
                throw JSError.type("Illegal invocation: expected an XMLSerializer receiver")
            }
            let argument = arguments.first ?? .undefined
            // Attr has its own wrapper and serializes to an empty string.
            if AttributeInterfaces.isAttribute(argument) { return .string("") }
            guard case .object(let object) = argument, let node = nodeWrapperTarget(object) else {
                throw JSError.type("XMLSerializer.serializeToString requires a Node or Attr")
            }
            do {
                return .domString(try XMLSerializer().serializeToString(node))
            } catch {
                throw JSHostException("InvalidStateError", "Node cannot be serialized to XML")
            }
        }
    }
}
