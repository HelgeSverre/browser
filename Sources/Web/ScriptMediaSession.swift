import CoreGraphics
import DOM
import Foundation
import JavaScript

/// What a document tells the system about the media it plays.
public struct ScriptMediaSessionState: Sendable {
    public enum Playback: String, Sendable { case none, paused, playing }

    public struct Position: Sendable {
        /// Infinite for a live stream.
        public let duration: Double
        public let playbackRate: Double
        public let position: Double
        /// The time at which the position held.
        public let updated: Date
    }

    public var title = ""
    public var artist = ""
    public var album = ""
    public var artwork: CGImage?
    public var playback = Playback.none
    public var position: Position?
    /// The actions that the document handles.
    public var actions: Set<ScriptMediaSessionAction.Kind> = []

    public init() {}
}

public struct ScriptMediaSessionAction: Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case play, pause, stop
        case seekBackward = "seekbackward"
        case seekForward = "seekforward"
        case seekTo = "seekto"
        case previousTrack = "previoustrack"
        case nextTrack = "nexttrack"
    }

    public let kind: Kind
    /// The distance of a relative seek, in seconds.
    public let seekOffset: Double?
    /// The target of an absolute seek, in seconds.
    public let seekTime: Double?

    public init(_ kind: Kind, seekOffset: Double? = nil, seekTime: Double? = nil) {
        self.kind = kind
        self.seekOffset = seekOffset
        self.seekTime = seekTime
    }
}

/// The shell decides which of its documents the system controls.
public protocol ScriptMediaSessionProvider: AnyObject, Sendable {
    /// Called in order for each document. Nil ends the session. The action
    /// callback may be used from any thread.
    func updateMediaSession(
        _ state: ScriptMediaSessionState?,
        for document: UUID,
        perform: @escaping @Sendable (ScriptMediaSessionAction) -> Void
    )
}

/// The Media Session API of one document.
final class ScriptMediaSession: ScriptMediaRequestQueue, JSReferenceHolder {
    /// The script-visible state of a MediaMetadata object.
    private final class Metadata: JSReferenceHolder {
        struct Image: Sendable {
            let url: URL
            let sizes: String
            let type: String

            /// The longer side of the largest size, or nothing for "any" size.
            var side: Int? {
                sizes.lowercased().split(separator: " ").compactMap { size in
                    let sides = size.split(separator: "x").compactMap { Int($0) }
                    return sides.count == 2 ? sides.max() : nil
                }.max()
            }
        }

        var title = ""
        var artist = ""
        var album = ""
        var images: [Image] = []
        /// The frozen array that script reads.
        var artwork: JSObject?
        weak var session: ScriptMediaSession?

        func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(artwork.map(JSValue.object)) }
        func releaseReferences() { artwork = nil }

        static func require(_ receiver: JSValue) throws -> Metadata {
            guard case .object(let object) = receiver, let state = object.hostState as? Metadata else {
                throw JSError.type("Expected a MediaMetadata receiver")
            }
            return state
        }
    }

    private enum Message: Sendable {
        case action(ScriptMediaSessionAction)
        case artwork(CGImage?, generation: Int)
    }

    /// Artwork is decoded large enough for the system's biggest display of it.
    private static let artworkPixels = 512

    private let id = UUID()
    private let inbox = DocumentInbox<Message>()
    private weak var bridge: ScriptBridge?
    private var metadata: JSObject?
    private var handlers: [(kind: ScriptMediaSessionAction.Kind, function: JSObject)] = []
    private var state = ScriptMediaSessionState()
    private var loading: Task<Void, Never>?
    private var generation = 0
    private var isPublished = false
    private var freeze: JSCallback?

    deinit { loading?.cancel() }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        handlers.claimStorage()
        for handler in handlers { graph.visit(.object(handler.function)) }
        graph.visit(metadata.map(JSValue.object))
    }

    func releaseReferences() {
        handlers = []
        metadata = nil
    }

    // MARK: Delivery

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) { inbox.observe(wake) }

    func deliver(before deadline: ContinuousClock.Instant?) {
        switch inbox.take(before: deadline)?.message {
        case .action(let action): perform(action)
        case .artwork(let image, let generation) where generation == self.generation:
            state.artwork = image
            publish()
        case .artwork, nil: return
        }
    }

    /// The document closes.
    func cancelAll() {
        loading?.cancel()
        inbox.removeAll { _ in true }
        releaseReferences()
        state = ScriptMediaSessionState()
        publish()
    }

    private func perform(_ action: ScriptMediaSessionAction) {
        guard let bridge, let function = handlers.first(where: { $0.kind == action.kind })?.function else {
            return
        }
        // The user pressed a key or button for this document.
        let key = KeyboardEventDetails(key: "MediaPlayPause", code: "MediaPlayPause")
        bridge.windowDocument.notifyActivation(.key(key, down: true), at: bridge.timers.now())
        do {
            let context = bridge.context
            let details = try context.makeObject()
            details["action"] = .string(action.kind.rawValue)
            if let offset = action.seekOffset { details["seekOffset"] = .number(offset) }
            if let time = action.seekTime { details["seekTime"] = .number(time) }
            _ = try context.invoke(
                try context.callback(from: .object(function)),
                arguments: [.object(details)]
            )
        } catch {
            bridge.reportException(error)
        }
    }

    // MARK: Publication

    private func publish() {
        guard let provider = bridge?.mediaCapture as? any ScriptMediaSessionProvider else { return }
        let isEmpty = metadata == nil && handlers.isEmpty && state.playback == .none && state.position == nil
        guard !isEmpty || isPublished else { return }
        isPublished = !isEmpty
        state.actions = Set(handlers.map(\.kind))
        provider.updateMediaSession(isEmpty ? nil : state, for: id) { [inbox] action in
            inbox.post(.action(action), at: .now)
        }
    }

    private func metadataChanged(artwork isNewArtwork: Bool) {
        let metadata = metadata?.hostState as? Metadata
        state.title = metadata?.title ?? ""
        state.artist = metadata?.artist ?? ""
        state.album = metadata?.album ?? ""
        if isNewArtwork { loadArtwork(metadata?.images ?? []) }
        publish()
    }

    private func loadArtwork(_ images: [Metadata.Image]) {
        loading?.cancel()
        loading = nil
        generation += 1
        state.artwork = nil
        guard !images.isEmpty, let bridge, bridge.mediaCapture is any ScriptMediaSessionProvider,
            let session = bridge.frames?.session
        else { return }
        // The smallest image that fills the target comes first, then the larger
        // ones, then those that have to be enlarged.
        let target = Self.artworkPixels
        func rank(_ image: Metadata.Image) -> (Int, Int) {
            let side = image.side ?? target
            return side >= target ? (0, side) : (1, -side)
        }
        let urls = images.sorted { rank($0) < rank($1) }.map(\.url)
        let resources = Resources(
            base: bridge.location.url,
            session: session,
            network: bridge.policy.network
        )
        loading = Task(priority: .utility) { @Sendable [inbox, generation, policy = bridge.policy] in
            for url in urls {
                guard let file = try? await resources.image(url, policy: policy) else { continue }
                let image = IconDecoder.decode(file.data, mediaType: file.mimeType, targetPixels: target)
                guard let image else { continue }
                inbox.post(.artwork(image, generation: generation), at: .now)
                return
            }
        }
    }

    // MARK: Interfaces

    private var isInstalled = false
    private var installedObject: JSObject?
    private var initialFreeze: Result<JSCallback, Error>?

    func installLazy(
        on navigator: Navigator.Installed,
        in bridge: ScriptBridge,
        objectFreeze: Result<JSCallback, Error>? = nil
    ) {
        self.bridge = bridge
        self.initialFreeze = objectFreeze
        bridge.context.defineLazyGlobals(schema: LazyWebAPIs.mediaSession) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            _ = self.ensureInstalled(in: bridge)
        }
        navigator.defineGetter("mediaSession") { [weak self, weak bridge] in
            guard let self, let bridge else { return .undefined }
            return .object(self.ensureInstalled(in: bridge))
        }
    }

    @discardableResult
    private func ensureInstalled(in bridge: ScriptBridge) -> JSObject {
        if let installedObject { return installedObject }
        isInstalled = true
        self.bridge = bridge
        let context = bridge.context
        installMetadata(in: context)
        let prototype = context.installHostInterface("MediaSession") { interface in
            interface.accessor(
                "metadata",
                get: { try Self.require($0).metadata.map(JSValue.object) ?? .null },
                set: { receiver, value in
                    let session = try Self.require(receiver)
                    if value.isNullish {
                        session.metadata = nil
                    } else {
                        let metadata = try Metadata.require(value)
                        if case .object(let object) = value { session.metadata = object }
                        metadata.session = session
                    }
                    session.metadataChanged(artwork: true)
                }
            )
            interface.accessor(
                "playbackState",
                get: { .string(try Self.require($0).state.playback.rawValue) },
                set: { [weak context] receiver, value in
                    let session = try Self.require(receiver)
                    guard let context,
                        let playback = ScriptMediaSessionState.Playback(rawValue: try context.string(value))
                    else { return }
                    session.state.playback = playback
                    session.publish()
                }
            )
            interface.method("setActionHandler", length: 2) { [weak context] receiver, arguments in
                let session = try Self.require(receiver)
                guard let context else { return .undefined }
                let handler = try arguments.required(1)
                let name = try context.string(arguments[0])
                guard let kind = ScriptMediaSessionAction.Kind(rawValue: name) else {
                    throw JSError.type("'\(name)' is not a supported media session action")
                }
                if !handler.isNullish { _ = try context.callback(from: handler) }
                session.handlers.removeAll { $0.kind == kind }
                if case .object(let function) = handler { session.handlers.append((kind, function)) }
                session.publish()
                return .undefined
            }
            interface.method("setPositionState", length: 0) { [weak context] receiver, arguments in
                let session = try Self.require(receiver)
                guard let context else { return .undefined }
                session.state.position = try Self.position(arguments.first, in: context)
                session.publish()
                return .undefined
            }
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = self
        installedObject = object
        return object
    }

    func install(on navigator: Navigator.Installed, in bridge: ScriptBridge) {
        let object = ensureInstalled(in: bridge)
        JSHostSlot("mediaSession")[navigator.object] = .object(object)
        navigator.defineGetter("mediaSession") { [weak object] in object.map(JSValue.object) ?? .undefined }
    }

    private static func require(_ receiver: JSValue) throws -> ScriptMediaSession {
        guard case .object(let object) = receiver, let state = object.hostState as? ScriptMediaSession else {
            throw JSError.type("Expected a MediaSession receiver")
        }
        return state
    }

    /// An empty dictionary clears the position.
    private static func position(
        _ value: JSValue?,
        in context: JSContext
    ) throws -> ScriptMediaSessionState.Position? {
        let options = try ScriptAudioOptions(value, in: context)
        let duration = try options.member("duration").map(context.number)
        let rate = try options.double("playbackRate")
        let position = try options.double("position")
        guard duration != nil || rate != nil || position != nil else { return nil }
        guard let duration, duration >= 0 else {
            throw JSError.type("The duration must be a number from zero on")
        }
        guard rate != 0 else { throw JSError.type("The playback rate must not be zero") }
        guard (0...duration).contains(position ?? 0) else {
            throw JSError.type("The position must be within the duration")
        }
        return .init(
            duration: duration,
            playbackRate: rate ?? 1,
            position: position ?? 0,
            updated: Date()
        )
    }

    private func installMetadata(in context: JSContext) {
        // Use the realm's intrinsic before any script can replace Object.freeze.
        freeze = try? (initialFreeze ?? context.objectFreeze()).get()
        let interface = context.installHostInterface("MediaMetadata", length: 0) {
            [weak self] object, arguments in
            guard let self, let context = bridge?.context else {
                throw JSError.host("MediaMetadata realm closed")
            }
            let options = try ScriptAudioOptions(arguments.first, in: context)
            let metadata = Metadata()
            metadata.album = try options.member("album").map(context.string) ?? ""
            metadata.artist = try options.member("artist").map(context.string) ?? ""
            try setArtwork(options.member("artwork"), of: metadata, in: context)
            metadata.title = try options.member("title").map(context.string) ?? ""
            object.hostState = metadata
        }
        let texts: [(String, ReferenceWritableKeyPath<Metadata, String>)] = [
            ("title", \.title), ("artist", \.artist), ("album", \.album),
        ]
        for (name, keyPath) in texts {
            interface.accessor(
                name,
                get: { .string(try Metadata.require($0)[keyPath: keyPath]) },
                set: { [weak context] receiver, value in
                    let metadata = try Metadata.require(receiver)
                    guard let context else { return }
                    metadata[keyPath: keyPath] = try context.string(value)
                    metadata.session?.changed(metadata, artwork: false)
                }
            )
        }
        interface.accessor(
            "artwork",
            get: { try Metadata.require($0).artwork.map(JSValue.object) ?? .undefined },
            set: { [weak self, weak context] receiver, value in
                let metadata = try Metadata.require(receiver)
                guard let context else { return }
                try self?.setArtwork(value, of: metadata, in: context)
                metadata.session?.changed(metadata, artwork: true)
            }
        )
    }

    private func changed(_ changed: Metadata, artwork: Bool) {
        if metadata?.hostState as? Metadata === changed { metadataChanged(artwork: artwork) }
    }

    private func setArtwork(_ value: JSValue?, of metadata: Metadata, in context: JSContext) throws {
        guard let bridge, let freeze else {
            throw JSError.host("MediaMetadata realm closed")
        }
        var images: [Metadata.Image] = []
        for item in try value.map(context.iterate) ?? [] {
            let options = try ScriptAudioOptions(item, in: context)
            let sizes = try options.member("sizes").map(context.string) ?? ""
            guard let source = try options.member("src").map(context.string) else {
                throw JSError.type("An artwork image requires a src")
            }
            let type = try options.member("type").map(context.string) ?? ""
            guard let href = URLRecord.parse(source, base: bridge.documentBaseURL)?.href,
                let url = URL(string: href)
            else {
                throw JSError.type("'\(source)' is not a valid URL")
            }
            images.append(.init(url: url, sizes: sizes, type: type))
        }
        let objects = try images.map { image -> JSValue in
            let object = try context.makeObject()
            object["src"] = .string(image.url.absoluteString)
            object["sizes"] = .string(image.sizes)
            object["type"] = .string(image.type)
            return try context.invoke(freeze, arguments: [.object(object)])
        }
        let array = try context.invoke(freeze, arguments: [try context.makeArray(objects)])
        guard case .object(let object) = array else { return }
        metadata.images = images
        metadata.artwork = object
    }
}
