import CSS
import DOM
import JavaScript
import Networking

extension ClientHintPreferences {
    var mediaPreferences: MediaPreferences {
        MediaPreferences(
            dark: dark,
            reducedMotion: reducedMotion,
            reducedTransparency: reducedTransparency,
            increasedContrast: increasedContrast
        )
    }
}

extension ScriptPolicy {
    var mediaPreferences: MediaPreferences { network?.clientHints.preferences?.mediaPreferences ?? .init() }
}

final class ScriptMediaQueryList {
    private var query: MediaQuery
    let media: String
    let target = DOMEventTarget()
    let object: JSObject
    private(set) var matches: Bool
    private var reportedMatches: Bool

    init(source: String, viewportWidth: Double, preferences: MediaPreferences, object: JSObject) {
        self.object = object
        media = source.trimmingCharacters(in: .whitespacesAndNewlines)
        query = MediaQuery(source, preferences: preferences)
        matches = query.matches(viewportWidth: viewportWidth)
        reportedMatches = matches
    }

    func update(width: Double, preferences: MediaPreferences?) {
        if let preferences { query = MediaQuery(media, preferences: preferences) }
        matches = query.matches(viewportWidth: width)
    }

    var hasChange: Bool { reportedMatches != matches }

    func takeChange() -> Bool {
        guard hasChange else { return false }
        reportedMatches = matches
        return true
    }
}

extension ScriptBridge {
    func installMediaQueries() {
        let prototype = context.installHostInterface("MediaQueryList", inheriting: events.targetPrototype)
        window.defineHostFunction("matchMedia") { [weak self] arguments in
            guard let self else { return .undefined }
            let source = try context.string(arguments.first ?? .undefined)
            let list = ScriptMediaQueryList(
                source: source,
                viewportWidth: viewportWidth,
                preferences: policy.mediaPreferences,
                object: context.makeHostObject(prototype: prototype)
            )
            appendMediaQueryList(list)
            register(list.object, for: list.target)
            list.object.hostState = list.target
            eventListeners.installHandler("change", on: list.object, target: list.target)
            list.object.defineAccessor("media", getter: { [weak list] in .string(list?.media ?? "") })
            list.object.defineAccessor("matches", getter: { [weak list] in .boolean(list?.matches ?? false) })
            for (name, adding) in [("addListener", true), ("removeListener", false)] {
                list.object.defineHostFunction(name) { [weak self, weak list] arguments in
                    guard let self, let list, let value = arguments.first, case .object = value else {
                        return .undefined
                    }
                    try eventListeners.update(value, for: "change", on: list.target, adding: adding)
                    return .undefined
                }
            }
            return .object(list.object)
        }
    }
}
