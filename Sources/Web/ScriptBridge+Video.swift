import DOM
import Foundation
import JavaScript

/// Host state for `MediaError`.
final class ScriptMediaError {
    let code: Int
    let message: String

    init(code: Int, message: String = "") {
        self.code = code
        self.message = message
    }
}

/// Host state for `VideoPlaybackQuality`.
final class ScriptVideoPlaybackQuality {
    let creationTime: Double
    let totalVideoFrames: UInt64
    let droppedVideoFrames: UInt64
    let corruptedVideoFrames: UInt64

    init(
        creationTime: Double,
        totalVideoFrames: UInt64,
        droppedVideoFrames: UInt64,
        corruptedVideoFrames: UInt64
    ) {
        self.creationTime = creationTime
        self.totalVideoFrames = totalVideoFrames
        self.droppedVideoFrames = droppedVideoFrames
        self.corruptedVideoFrames = corruptedVideoFrames
    }
}

/// Host state for `PictureInPictureWindow`.
final class ScriptPictureInPictureWindow: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    var width: Double
    var height: Double

    init(width: Double, height: Double, events: EventInterfaces) {
        self.width = width
        self.height = height
        self.listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        listeners.removeAll()
    }
}

/// Manages `HTMLVideoElement.requestVideoFrameCallback` / `cancelVideoFrameCallback`.
final class ScriptVideoFrameCallbacks {
    private struct Entry {
        let id: Int
        let callback: JSCallback
    }

    private var nextID = 0
    private var entries: [ObjectIdentifier: [Entry]] = [:]

    func schedule(_ callback: JSCallback, for node: Node) -> Int {
        nextID &+= 1
        let id = nextID
        entries[ObjectIdentifier(node), default: []].append(Entry(id: id, callback: callback))
        return id
    }

    func cancel(_ id: Int, for node: Node) {
        let key = ObjectIdentifier(node)
        guard var list = entries[key] else { return }
        list.removeAll { $0.id == id }
        entries[key] = list.isEmpty ? nil : list
    }

    func hasPending(for node: Node) -> Bool {
        !(entries[ObjectIdentifier(node)]?.isEmpty ?? true)
    }

    func notifyFrame(
        for node: Node,
        mediaTime: Double,
        width: Int,
        height: Int,
        presentedFrames: UInt64,
        in bridge: ScriptBridge
    ) {
        let key = ObjectIdentifier(node)
        guard let list = entries.removeValue(forKey: key), !list.isEmpty else { return }
        let now = bridge.events.clock.timestamp(at: bridge.timers.now())
        for entry in list {
            do {
                let metadata = try bridge.context.makeObject()
                metadata["presentationTime"] = .number(now)
                metadata["expectedDisplayTime"] = .number(now)
                metadata["mediaTime"] = .number(mediaTime)
                metadata["width"] = .number(Double(max(0, width)))
                metadata["height"] = .number(Double(max(0, height)))
                metadata["presentedFrames"] = .number(Double(presentedFrames))
                metadata["processingDuration"] = .number(0)
                _ = try bridge.context.invoke(
                    entry.callback,
                    this: .undefined,
                    arguments: [.number(now), .object(metadata)]
                )
            } catch {
                bridge.reportException(error)
            }
        }
    }

    func close() {
        entries.removeAll()
    }
}

extension ScriptBridge {
    func installMediaErrorPrototype(staged: Bool = false) -> JSObject {
        let constants: [(String, JSValue)] = [
            ("MEDIA_ERR_ABORTED", .number(1)),
            ("MEDIA_ERR_NETWORK", .number(2)),
            ("MEDIA_ERR_DECODE", .number(3)),
            ("MEDIA_ERR_SRC_NOT_SUPPORTED", .number(4)),
        ]
        let configure: (JSHostInterface) -> Void = { interface in
            interface.defineConstants(constants)
            interface.getter("code") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptMediaError
                else { throw JSError.type("Expected a MediaError") }
                return .number(Double(state.code))
            }
            interface.getter("message") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptMediaError
                else { throw JSError.type("Expected a MediaError") }
                return .string(state.message)
            }
        }
        return staged
            ? context.makeLazyHostInterface("MediaError", configure: configure)
            : context.installHostInterface("MediaError", configure: configure)
    }

    func installVideoPlaybackQualityPrototype(staged: Bool = false) -> JSObject {
        let configure: (JSHostInterface) -> Void = { interface in
            interface.getter("creationTime") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptVideoPlaybackQuality
                else { throw JSError.type("Expected a VideoPlaybackQuality") }
                return .number(state.creationTime)
            }
            interface.getter("totalVideoFrames") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptVideoPlaybackQuality
                else { throw JSError.type("Expected a VideoPlaybackQuality") }
                return .number(Double(state.totalVideoFrames))
            }
            interface.getter("droppedVideoFrames") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptVideoPlaybackQuality
                else { throw JSError.type("Expected a VideoPlaybackQuality") }
                return .number(Double(state.droppedVideoFrames))
            }
            interface.getter("corruptedVideoFrames") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptVideoPlaybackQuality
                else { throw JSError.type("Expected a VideoPlaybackQuality") }
                return .number(Double(state.corruptedVideoFrames))
            }
        }
        return staged
            ? context.makeLazyHostInterface("VideoPlaybackQuality", configure: configure)
            : context.installHostInterface("VideoPlaybackQuality", configure: configure)
    }

    private static let pipWindowSlot = JSHostSlot("pictureInPictureWindow")

    func installPictureInPictureInterfaces(staged: Bool = false) -> (window: JSObject, event: JSObject) {
        let configureWindow: (JSHostInterface) -> Void = { interface in
            interface.getter("width") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptPictureInPictureWindow
                else { throw JSError.type("Expected a PictureInPictureWindow") }
                return .number(state.width)
            }
            interface.getter("height") { receiver in
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptPictureInPictureWindow
                else { throw JSError.type("Expected a PictureInPictureWindow") }
                return .number(state.height)
            }
            interface.accessor(
                "onresize",
                get: { receiver in
                    guard case .object(let object) = receiver,
                        let state = object.hostState as? ScriptPictureInPictureWindow
                    else { throw JSError.type("Expected a PictureInPictureWindow") }
                    return state.listeners.handler("resize", on: state.target)
                },
                set: { receiver, value in
                    guard case .object(let object) = receiver,
                        let state = object.hostState as? ScriptPictureInPictureWindow
                    else { throw JSError.type("Expected a PictureInPictureWindow") }
                    state.listeners.setHandler("resize", on: state.target, to: value)
                }
            )
        }
        let windowProto =
            staged
            ? context.makeLazyHostInterface(
                "PictureInPictureWindow",
                inheriting: events.targetPrototype,
                configure: configureWindow
            )
            : context.installHostInterface(
                "PictureInPictureWindow",
                inheriting: events.targetPrototype,
                configure: configureWindow
            )
        let pipWindowSlot = Self.pipWindowSlot
        let initEvent: (JSObject, [JSValue]) throws -> Void = { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard case .object = options else {
                throw JSError.type("PictureInPictureEvent requires an init dictionary")
            }
            let winValue = try context.property("pictureInPictureWindow", of: options)
            guard case .object(let winObj) = winValue,
                winObj.hostState is ScriptPictureInPictureWindow
            else {
                throw JSError.type("pictureInPictureWindow must be a PictureInPictureWindow")
            }
            pipWindowSlot[object] = .object(winObj)
        }
        let eventInterface =
            staged
            ? context.makeLazyHostInterface(
                "PictureInPictureEvent",
                length: 2,
                inheriting: events.eventPrototype,
                initialize: initEvent
            )
            : context.installHostInterface(
                "PictureInPictureEvent",
                length: 2,
                inheriting: events.eventPrototype,
                initialize: initEvent
            )
        eventInterface.getter("pictureInPictureWindow") { receiver in
            guard case .object(let object) = receiver,
                let value = pipWindowSlot[object]
            else { throw JSError.type("Expected a PictureInPictureEvent") }
            return value
        }
        return (windowProto, eventInterface.prototype)
    }

    func installDocumentPictureInPicture(on prototype: JSHostInterface) {
        prototype.getter("pictureInPictureEnabled") { [weak self] receiver in
            guard let self else { return .boolean(false) }
            let owner = try wrappedParent(receiver, as: .document)
            return .boolean(owner === document && !isClosed)
        }
        prototype.getter("pictureInPictureElement") { [weak self] receiver in
            guard let self else { return .null }
            let owner = try wrappedParent(receiver, as: .document)
            guard owner === document else { return .null }
            return wrap(pictureInPictureElement)
        }
        prototype.method("exitPictureInPicture", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            let promise = try context.makePromise()
            guard owner === document, try leavePictureInPicture() else {
                try context.reject(
                    promise,
                    because: JSHostException(
                        "InvalidStateError",
                        "No active picture-in-picture element"
                    )
                )
                return promise.value
            }
            try context.resolve(promise, with: .undefined)
            return promise.value
        }
    }

    private func dispatchPiPEvent(
        _ type: String,
        windowObject: JSObject,
        on target: JSObject
    ) throws {
        try events.dispatch(
            DOMEvent(type: type, bubbles: true, cancelable: false),
            on: target,
            prototype: pipInterfaces.event
        ) { eventObj in
            Self.pipWindowSlot[eventObj] = .object(windowObject)
        }
    }

    func installAudioFactory(for prototype: JSObject) {
        context.installHostFactory("Audio", prototype: prototype) { [weak self] arguments in
            guard let self else { return .undefined }
            let node = Node(tag: "audio", namespace: .html)
            node.setAttribute("preload", value: "auto")
            if let first = arguments.first {
                if case .undefined = first {
                } else {
                    node.setAttribute("src", value: try context.string(first))
                }
            }
            return wrapNewNode(node)
        }
    }

    func installAudioPrototype(_ prototype: JSHostInterface, installFactory: Bool = true) {
        if installFactory { installAudioFactory(for: prototype.prototype) }
    }

    private func videoElement(_ receiver: JSValue) throws -> VideoElement {
        let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
        return video.element(for: node)
    }

    private func mediaNode(_ receiver: JSValue) throws -> Node {
        try wrappedElement(receiver, as: .webHTMLMediaElement)
    }

    private func timelineElement(_ receiver: JSValue) throws -> VideoElement? {
        let node = try mediaNode(receiver)
        guard node.htmlInterface == .webHTMLVideoElement || mediaPresentation.isBound(to: node) else {
            return nil
        }
        return video.element(for: node)
    }

    func installMediaPrototype(_ prototype: JSHostInterface) {
        prototype.defineConstants([
            ("NETWORK_EMPTY", .number(0)), ("NETWORK_IDLE", .number(1)),
            ("NETWORK_LOADING", .number(2)), ("NETWORK_NO_SOURCE", .number(3)),
            ("HAVE_NOTHING", .number(0)), ("HAVE_METADATA", .number(1)),
            ("HAVE_CURRENT_DATA", .number(2)), ("HAVE_FUTURE_DATA", .number(3)),
            ("HAVE_ENOUGH_DATA", .number(4)),
        ])

        for name in ["paused", "ended", "seeking"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                guard let element = try timelineElement(receiver) else {
                    let element = audio.element(for: try mediaNode(receiver))
                    switch name {
                    case "paused": return .boolean(element.paused)
                    case "ended": return .boolean(element.ended)
                    default: return .boolean(element.seeking)
                    }
                }
                switch name {
                case "paused": return .boolean(element.paused)
                case "ended": return .boolean(element.ended)
                default: return .boolean(element.seeking)
                }
            }
        }
        for name in ["networkState", "readyState"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                guard let element = try timelineElement(receiver) else { return .number(0) }
                return .number(Double(name == "networkState" ? element.networkState : element.readyState))
            }
        }
        prototype.getter("currentSrc") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let element = try timelineElement(receiver) else {
                let node = try mediaNode(receiver)
                return reflectedURL(node["src"], of: node)
            }
            return .string(element.currentSrc)
        }
        prototype.getter("duration") { [weak self] receiver in
            guard let self else { return .undefined }
            if let element = try timelineElement(receiver) { return .number(element.duration) }
            return .number(audio.element(for: try mediaNode(receiver)).duration)
        }
        prototype.getter("error") { [weak self] receiver in
            guard let self else { return .undefined }
            let code: Int
            let message: String
            if let element = try timelineElement(receiver) {
                guard let errCode = element.errorCode else { return .null }
                code = errCode
                message = element.errorMessage
            } else {
                let element = audio.element(for: try mediaNode(receiver))
                guard let errCode = element.errorCode else { return .null }
                code = errCode
                message = element.errorMessage
            }
            let error = context.makeHostObject(prototype: mediaErrorPrototype)
            error.hostState = ScriptMediaError(code: code, message: message)
            return .object(error)
        }
        for name in ["buffered", "played", "seekable"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                guard let element = try timelineElement(receiver) else {
                    let element = audio.element(for: try mediaNode(receiver))
                    switch name {
                    case "buffered": return makeTimeRanges(element.buffered)
                    case "seekable": return makeTimeRanges(element.seekable)
                    default:
                        let time = element.currentTime
                        return makeTimeRanges(time > 0 ? [0...time] : [])
                    }
                }
                let ranges: [ClosedRange<Double>]
                switch name {
                case "buffered", "seekable": ranges = element.buffered
                default:
                    let time = element.currentTime
                    ranges = time > 0 ? [0...time] : []
                }
                return makeTimeRanges(ranges)
            }
        }

        prototype.accessor(
            "src",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try mediaNode(receiver)
                return reflectedURL(node["src"], of: node)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try mediaNode(receiver)
                let source = try context.string(value)
                node.setAttribute("src", value: source)
                attributeDidChange("src", on: node)
                if node.htmlInterface == .webHTMLVideoElement {
                    try video.load(video.element(for: node), in: self)
                }
                needsLayout = true
            }
        )
        prototype.accessor(
            "crossOrigin",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                guard let raw = try mediaNode(receiver)["crossorigin"] else { return .null }
                return .string(raw.asciiLowercased == "use-credentials" ? "use-credentials" : "anonymous")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try mediaNode(receiver)
                switch value {
                case .null, .undefined: node.removeAttribute("crossorigin")
                default: node.setAttribute("crossorigin", value: try context.string(value))
                }
                attributeDidChange("crossorigin", on: node)
            }
        )
        for name in ["autoplay", "loop", "controls"] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return .boolean(try mediaNode(receiver)[name] != nil)
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try mediaNode(receiver)
                    if value.isTruthy {
                        node.setAttribute(name, value: "")
                    } else {
                        node.removeAttribute(name)
                    }
                    attributeDidChange(name, on: node)
                }
            )
        }
        prototype.accessor(
            "muted",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                if let element = try timelineElement(receiver) { return .boolean(element.muted) }
                return .boolean(audio.element(for: try mediaNode(receiver)).muted)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                if let element = try timelineElement(receiver) {
                    element.muted = value.isTruthy
                    try video.applyVolume(element, in: self)
                } else {
                    let element = audio.element(for: try mediaNode(receiver))
                    element.muted = value.isTruthy
                    audio.applyVolume(element, in: self)
                }
            }
        )
        prototype.accessor(
            "defaultMuted",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try mediaNode(receiver)["muted"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try mediaNode(receiver)
                if value.isTruthy {
                    node.setAttribute("muted", value: "")
                } else {
                    node.removeAttribute("muted")
                }
                attributeDidChange("muted", on: node)
            }
        )
        for name in ["volume", "playbackRate", "defaultPlaybackRate"] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    guard let element = try timelineElement(receiver) else {
                        let element = audio.element(for: try mediaNode(receiver))
                        switch name {
                        case "volume": return .number(element.volume)
                        case "playbackRate": return .number(element.playbackRate)
                        default: return .number(1)
                        }
                    }
                    switch name {
                    case "volume": return .number(element.volume)
                    case "playbackRate": return .number(element.playbackRate)
                    default: return .number(element.defaultPlaybackRate)
                    }
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let number = try context.number(value)
                    guard number.isFinite else {
                        throw JSError.type("Expected a finite media rate or volume")
                    }
                    guard let element = try timelineElement(receiver) else {
                        let element = audio.element(for: try mediaNode(receiver))
                        switch name {
                        case "volume":
                            guard (0...1).contains(number) else {
                                throw JSHostException(
                                    "IndexSizeError",
                                    "Volume must be between zero and one"
                                )
                            }
                            element.volume = number
                            audio.applyVolume(element, in: self)
                        case "playbackRate":
                            guard number >= 0 else {
                                throw JSHostException(
                                    "NotSupportedError",
                                    "Negative playback rates are unavailable"
                                )
                            }
                            element.playbackRate = number
                            audio.applyRate(element, in: self)
                        default: break
                        }
                        return
                    }
                    switch name {
                    case "volume":
                        guard (0...1).contains(number) else {
                            throw JSHostException("IndexSizeError", "Volume must be between zero and one")
                        }
                        element.volume = number
                        try video.applyVolume(element, in: self)
                    case "playbackRate":
                        // Both native clocks take a Float rate and decode forward.
                        guard number >= 0, Float(number).isFinite else {
                            throw JSHostException(
                                "NotSupportedError",
                                "Unsupported playback rate"
                            )
                        }
                        element.playbackRate = number
                        video.applyRate(element, in: self)
                    default:
                        element.defaultPlaybackRate = number
                    }
                }
            )
        }
        prototype.accessor(
            "preservesPitch",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let preservesPitch = try timelineElement(receiver).map(\.preservesPitch) ?? true
                return .boolean(preservesPitch)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                if let element = try timelineElement(receiver) {
                    element.preservesPitch = value.isTruthy
                }
            }
        )
        prototype.accessor(
            "currentTime",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                guard let element = try timelineElement(receiver) else {
                    return .number(audio.element(for: try mediaNode(receiver)).currentTime)
                }
                return .number(mediaPresentation.currentTime(for: element.node) ?? element.currentTime)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let time = try context.number(value)
                guard time.isFinite else { throw JSError.type("Expected a finite media time") }
                if let element = try timelineElement(receiver) {
                    try video.seek(element, to: time, in: self)
                } else {
                    try audio.seek(audio.element(for: try mediaNode(receiver)), to: time, in: self)
                }
            }
        )
        prototype.method("load", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            if let element = try timelineElement(receiver) {
                try video.load(element, in: self)
            }
            return .undefined
        }
        prototype.method("play", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            guard let element = try timelineElement(receiver) else {
                return try audio.play(audio.element(for: mediaNode(receiver)), in: self)
            }
            if let promise = try mediaPresentation.play(node: element.node, in: self) { return promise }
            return try video.play(element, in: self)
        }
        prototype.method("pause", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            if let element = try timelineElement(receiver) {
                if !(try mediaPresentation.pause(node: element.node, in: self)) {
                    try video.pause(element, in: self)
                }
            } else {
                try audio.pause(audio.element(for: mediaNode(receiver)), in: self)
            }
            return .undefined
        }
        prototype.method("fastSeek", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let time = try context.number(arguments.first ?? .undefined)
            guard time.isFinite else { throw JSError.type("Expected a finite media time") }
            if let element = try timelineElement(receiver) {
                try video.seek(element, to: time, in: self)
            } else {
                try audio.seek(audio.element(for: try mediaNode(receiver)), to: time, in: self)
            }
            return .undefined
        }
        prototype.method("canPlayType", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try mediaNode(receiver)
            return .string(VideoElement.canPlayType(try context.string(arguments.first ?? .undefined)))
        }
        reflectString("preload", on: prototype, kind: .webHTMLMediaElement)
        textTracks.installMediaElementMembers(on: prototype, in: self)
        installSourceObject(on: prototype)
        ScriptAudioOutput.installMediaElement(on: prototype, in: self)
    }

    func installVideoPrototype(_ prototype: JSHostInterface) {
        for (name, dimension) in [("width", \CGSize.width), ("height", \CGSize.height)] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                    return .number(Double(node.nonNegativeInteger(name) ?? 0))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                    node.setAttribute(name, value: String(max(0, try context.int32(value))))
                    attributeDidChange(name, on: node)
                    needsLayout = true
                }
            )
            prototype.getter(name == "width" ? "videoWidth" : "videoHeight") { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(
                    try videoElement(receiver).naturalSize[keyPath: dimension].rounded(.towardZero)
                )
            }
        }
        reflectURL("poster", on: prototype, kind: .webHTMLVideoElement)
        reflectBoolean("playsInline", attribute: "playsinline", on: prototype, kind: .webHTMLVideoElement)
        reflectBoolean(
            "disablePictureInPicture",
            attribute: "disablepictureinpicture",
            on: prototype,
            kind: .webHTMLVideoElement
        )
        prototype.method("getVideoPlaybackQuality", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let element = try videoElement(receiver)
            let quality = context.makeHostObject(prototype: videoPlaybackQualityPrototype)
            quality.hostState = ScriptVideoPlaybackQuality(
                creationTime: events.clock.timestamp(at: timers.now()),
                totalVideoFrames: element.totalVideoFrames,
                droppedVideoFrames: element.droppedVideoFrames,
                corruptedVideoFrames: element.corruptedVideoFrames
            )
            return .object(quality)
        }
        prototype.method("requestVideoFrameCallback", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
            guard let first = arguments.first, first.isCallable else {
                throw JSError.type("requestVideoFrameCallback requires a callback function")
            }
            let callback = try context.callback(from: first)
            return .number(Double(videoFrames.schedule(callback, for: node)))
        }
        prototype.method("cancelVideoFrameCallback", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
            guard let first = arguments.first else {
                throw JSError.type("cancelVideoFrameCallback requires a handle")
            }
            videoFrames.cancel(Int(try context.int32(first)), for: node)
            return .undefined
        }
        for type in ["enterpictureinpicture", "leavepictureinpicture"] {
            prototype.accessor(
                "on" + type,
                get: { [weak self] receiver in
                    guard let self else { return .null }
                    let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                    return eventListeners.handler(type, on: node)
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                    eventListeners.setHandler(type, on: node, to: value)
                }
            )
        }
        prototype.method("requestPictureInPicture", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
            let promise = try context.makePromise()
            do {
                try context.resolve(promise, with: .object(try enterPictureInPicture(node)))
            } catch let error as JSHostException {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
    }

    /// Whether a request to show a video in picture in picture would be granted now.
    func canEnterPictureInPicture(_ node: Node) -> Bool {
        !isClosed && node["disablepictureinpicture"] == nil && video.element(for: node).readyState > 0
    }

    /// Makes a video the document's picture-in-picture element, for script and for the host's
    /// menu alike. The page reports the change to the host, which shows the picture.
    @discardableResult
    func enterPictureInPicture(_ node: Node) throws -> JSObject {
        let element = video.element(for: node)
        if node["disablepictureinpicture"] != nil {
            throw JSHostException("InvalidStateError", "Picture-in-picture is disabled on this element")
        }
        guard element.readyState > 0 else {
            throw JSHostException("InvalidStateError", "Video metadata is not loaded")
        }
        if pictureInPictureElement === node, let pipWindowObject { return pipWindowObject }
        if let previous = pictureInPictureElement, previous !== node, let prevWin = pipWindowObject,
            case .object(let prevObj) = wrap(previous)
        {
            try dispatchPiPEvent("leavepictureinpicture", windowObject: prevWin, on: prevObj)
        }
        // The window opens at this size, and reports the sizes the user gives it afterwards.
        let size = PictureInPictureSource.initialWindowSize(for: element.naturalSize)
        let winObj = context.makeHostObject(prototype: pipInterfaces.window)
        winObj.hostState = ScriptPictureInPictureWindow(
            width: size.width,
            height: size.height,
            events: events
        )
        pictureInPictureElement = node
        pipWindowObject = winObj
        if case .object(let targetObj) = wrap(node) {
            try dispatchPiPEvent("enterpictureinpicture", windowObject: winObj, on: targetObj)
        }
        return winObj
    }

    /// The host's window has a new content size. Picture-in-Picture §4.3: the window object
    /// reports it and fires `resize`.
    func resizePictureInPictureWindow(width: Double, height: Double) throws {
        guard let state = pipWindowObject?.hostState as? ScriptPictureInPictureWindow,
            width.isFinite, height.isFinite, width > 0, height > 0,
            state.width != width || state.height != height
        else { return }
        state.width = width
        state.height = height
        _ = try state.target.dispatchEvent(DOMEvent(type: "resize"))
    }

    /// Ends picture in picture, for script and for the host alike. False when no element was in it.
    @discardableResult
    func leavePictureInPicture() throws -> Bool {
        guard let element = pictureInPictureElement else {
            pipWindowObject = nil
            return false
        }
        let windowObj = pipWindowObject
        pictureInPictureElement = nil
        pipWindowObject = nil
        if let windowObj, case .object(let targetObj) = wrap(element) {
            try dispatchPiPEvent("leavepictureinpicture", windowObject: windowObj, on: targetObj)
        }
        return true
    }
}
