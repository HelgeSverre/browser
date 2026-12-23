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

final class ScriptMediaQueryList: ScriptEventTarget {
    private var query: MediaQuery
    let media: String
    let target = DOMEventTarget()
    /// The registry of the realm, which reports the listeners it holds.
    let listeners: ScriptEventListeners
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
        listeners: ScriptEventListeners,
        emulatedType: String?,
        viewportProvider: (() -> CGSize?)? = nil
    ) {
        self.listeners = listeners
        self.viewportProvider = viewportProvider
        lastViewport = viewport
        media = source.trimmingCharacters(in: .whitespacesAndNewlines)
        query = MediaQuery(
            ScriptBridge.normalizeMediaQuery(media, emulatedType: emulatedType),
            preferences: preferences
        )
        cachedMatches = query.matches(viewport: viewport)
        reportedMatches = cachedMatches
    }

    static func from(_ receiver: JSValue) throws -> ScriptMediaQueryList {
        guard case .object(let object) = receiver, let list = object.hostState as? ScriptMediaQueryList
        else { throw JSError.type("Expected a MediaQueryList") }
        return list
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {}

    func update(width: Double, preferences: MediaPreferences?, emulatedType: String?) {
        if let preferences {
            let source = ScriptBridge.normalizeMediaQuery(media, emulatedType: emulatedType)
            query = MediaQuery(source, preferences: preferences)
        }
        let viewport = viewportProvider?() ?? CGSize(width: width, height: lastViewport.height)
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
        let prototype = context.installHostInterface("MediaQueryList", inheriting: events.targetPrototype) {
            interface in
            interface.getter("media") { .string(try ScriptMediaQueryList.from($0).media) }
            interface.getter("matches") { .boolean(try ScriptMediaQueryList.from($0).matches) }
            for (name, adding) in [("addListener", true), ("removeListener", false)] {
                interface.method(name, length: 1) { receiver, arguments in
                    let list = try ScriptMediaQueryList.from(receiver)
                    guard let value = arguments.first, case .object = value else { return .undefined }
                    try list.listeners.update(value, for: "change", on: list.target, adding: adding)
                    return .undefined
                }
            }
            interface.eventHandlers(["change"], ScriptMediaQueryList.from)
        }
        window.defineHostFunction("matchMedia", length: 1) { [weak self] arguments in
            guard let self else { return .undefined }
            let source = try context.string(arguments.first ?? .undefined)
            let viewport = clientGeometry?.viewport?.size ?? CGSize(width: viewportWidth, height: 0)
            let list = ScriptMediaQueryList(
                source: source,
                viewport: viewport,
                preferences: currentMediaPreferences,
                listeners: eventListeners,
                emulatedType: emulatedMediaType?(),
                viewportProvider: { [weak self] in self?.clientGeometry?.viewport?.size }
            )
            appendMediaQueryList(list)
            let object = context.makeHostObject(prototype: prototype)
            object.hostState = list
            register(object, for: list.target)
            return .object(object)
        }
    }
}
