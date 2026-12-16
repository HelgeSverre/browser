import CSS
import DOM
import JavaScript

final class ScriptMediaQueryList {
    let query: MediaQuery
    let media: String
    let target = DOMEventTarget()
    let object = JSObject()
    private(set) var matches: Bool

    init(source: String, viewportWidth: Double) {
        media = source.trimmingCharacters(in: .whitespacesAndNewlines)
        query = MediaQuery(source)
        matches = query.matches(viewportWidth: viewportWidth)
    }

    func update(width: Double) -> Bool {
        let previous = matches
        matches = query.matches(viewportWidth: width)
        return matches != previous
    }
}

extension ScriptBridge {
    func installMediaQueries() {
        window.defineHostFunction("matchMedia") { [weak self] arguments in
            guard let self else { return .undefined }
            let source = try context.string(arguments.first ?? .undefined)
            let list = ScriptMediaQueryList(source: source, viewportWidth: viewportWidth)
            appendMediaQueryList(list)
            register(list.object, for: list.target)
            installListeners(on: list.object, target: list.target)
            installEventHandler("onchange", on: list.object, target: list.target, type: "change")
            list.object.defineAccessor("media", getter: { [weak list] in .string(list?.media ?? "") })
            list.object.defineAccessor("matches", getter: { [weak list] in .boolean(list?.matches ?? false) })
            list.object.defineHostFunction("addListener") { [weak self, weak list] arguments in
                guard let self, let list else { return .undefined }
                guard let value = arguments.first, case .object = value else { return .undefined }
                let callback = try context.callback(from: value)
                let listener = Listener(
                    target: ObjectIdentifier(list.target),
                    type: "change",
                    callback: callback,
                    capture: false
                )
                try add(listener, to: list.target, options: .init())
                return .undefined
            }
            list.object.defineHostFunction("removeListener") { [weak self, weak list] arguments in
                guard let self, let list else { return .undefined }
                guard let value = arguments.first, case .object = value else { return .undefined }
                let callback = try context.callback(from: value)
                let listener = Listener(
                    target: ObjectIdentifier(list.target),
                    type: "change",
                    callback: callback,
                    capture: false
                )
                if let registration = listeners.removeValue(forKey: listener) {
                    registration.target.removeEventListener(listener.type, token: registration.token)
                }
                return .undefined
            }
            return .object(list.object)
        }
    }
}
