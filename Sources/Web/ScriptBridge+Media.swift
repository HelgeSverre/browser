import CSS
import CoreGraphics
import DOM
import JavaScript
import Networking

extension ClientHintPreferences {
    var mediaPreferences: MediaPreferences {
        MediaPreferences(
            dark: dark,
            reducedMotion: reducedMotion,
            reducedTransparency: reducedTransparency,
            increasedContrast: increasedContrast,
            fullscreen: false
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
    private let viewportProvider: (() -> CGSize?)?
    private var lastViewport: CGSize
    private var cachedMatches: Bool
    private var reportedMatches: Bool

    var matches: Bool {
        if let current = viewportProvider?(), current != lastViewport {
            lastViewport = current
            cachedMatches = query.matches(viewport: current)
        }
        return cachedMatches
    }

    init(
        source: String,
        viewport: CGSize,
        preferences: MediaPreferences,
        object: JSObject,
        viewportProvider: (() -> CGSize?)? = nil
    ) {
        self.object = object
        self.viewportProvider = viewportProvider
        lastViewport = viewport
        media = source.trimmingCharacters(in: .whitespacesAndNewlines)
        query = MediaQuery(source, preferences: preferences)
        cachedMatches = query.matches(viewport: viewport)
        reportedMatches = cachedMatches
    }

    convenience init(source: String, viewportWidth: Double, preferences: MediaPreferences, object: JSObject) {
        self.init(
            source: source,
            viewport: CGSize(width: viewportWidth, height: 0),
            preferences: preferences,
            object: object
        )
    }

    func update(width: Double, preferences: MediaPreferences?) {
        if let preferences { query = MediaQuery(media, preferences: preferences) }
        let viewport = viewportProvider?() ?? CGSize(width: width, height: lastViewport.height)
        lastViewport = viewport
        cachedMatches = query.matches(viewport: viewport)
    }

    func update(viewport: CGSize, preferences: MediaPreferences?) {
        if let preferences { query = MediaQuery(media, preferences: preferences) }
        lastViewport = viewport
        cachedMatches = query.matches(viewport: viewport)
    }

    var hasChange: Bool { reportedMatches != matches }

    func takeChange() -> Bool {
        let current = matches
        guard reportedMatches != current else { return false }
        reportedMatches = current
        return true
    }
}

extension ScriptBridge {
    func installMediaQueries() {
        let prototype = context.installHostInterface("MediaQueryList", inheriting: events.targetPrototype)
        window.defineHostFunction("matchMedia") { [weak self] arguments in
            guard let self else { return .undefined }
            let source = try context.string(arguments.first ?? .undefined)
            let viewport = clientGeometry?.viewport?.size ?? CGSize(width: viewportWidth, height: 0)
            let list = ScriptMediaQueryList(
                source: source,
                viewport: viewport,
                preferences: currentMediaPreferences,
                object: context.makeHostObject(prototype: prototype),
                viewportProvider: { [weak self] in self?.clientGeometry?.viewport?.size }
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
