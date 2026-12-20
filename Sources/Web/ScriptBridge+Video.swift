import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    private func videoElement(_ receiver: JSValue) throws -> VideoElement {
        let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
        return video.element(for: node)
    }

    private func mediaNode(_ receiver: JSValue) throws -> Node {
        let node = try wrappedElement(from: receiver)
        guard node.htmlInterface == .webHTMLVideoElement || node.htmlInterface == .webHTMLAudioElement else {
            throw JSError.type("Expected an HTMLMediaElement")
        }
        return node
    }

    /// Bind the state eagerly so an element keeps its source selection through
    /// wrapper collection and recreation. All public members live on prototypes.
    func installVideo(on object: JSObject, node: Node) {
        _ = object
        _ = video.element(for: node)
    }

    func installVideoMediaPrototype(_ prototype: JSHostInterface) {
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
                let element = try videoElement(receiver)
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
                let element = try videoElement(receiver)
                return .number(Double(name == "networkState" ? element.networkState : element.readyState))
            }
        }
        prototype.getter("currentSrc") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(try videoElement(receiver).currentSrc)
        }
        prototype.getter("duration") { [weak self] receiver in
            guard let self else { return .undefined }
            return .number(try videoElement(receiver).duration)
        }
        prototype.getter("error") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let code = try videoElement(receiver).errorCode else { return .null }
            let error = try context.makeObject()
            error.defineInterfaceConstants([
                ("MEDIA_ERR_ABORTED", .number(1)), ("MEDIA_ERR_NETWORK", .number(2)),
                ("MEDIA_ERR_DECODE", .number(3)), ("MEDIA_ERR_SRC_NOT_SUPPORTED", .number(4)),
            ])
            error["code"] = .number(Double(code))
            error["message"] = .string("")
            return .object(error)
        }
        for name in ["buffered", "played", "seekable"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let element = try videoElement(receiver)
                let ranges: [ClosedRange<Double>]
                switch name {
                case "buffered", "seekable": ranges = element.buffered
                default:
                    let time = element.currentTime
                    ranges = time > 0 ? [0...time] : []
                }
                return try makeTimeRanges(ranges)
            }
        }

        prototype.accessor(
            "src",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                return reflectedURL(node["src"], of: node)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                let source = try context.string(value)
                node.setAttribute("src", value: source)
                attributeDidChange("src", on: node)
                let element = video.element(for: node)
                try video.load(element, in: self)
                needsLayout = true
            }
        )
        reflectCrossOrigin(on: prototype, kind: .webHTMLVideoElement)
        reflectString("preload", on: prototype, kind: .webHTMLVideoElement)
        for name in ["autoplay", "loop", "controls"] {
            reflectBoolean(name, on: prototype, kind: .webHTMLVideoElement)
        }
        prototype.accessor(
            "muted",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try videoElement(receiver).muted)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let element = try videoElement(receiver)
                element.muted = value.isTruthy
                video.applyVolume(element, in: self)
            }
        )
        prototype.accessor(
            "defaultMuted",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try wrappedElement(receiver, as: .webHTMLVideoElement)["muted"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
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
                    let element = try videoElement(receiver)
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
                    let element = try videoElement(receiver)
                    switch name {
                    case "volume":
                        guard (0...1).contains(number) else {
                            throw JSHostException("IndexSizeError", "Volume must be between zero and one")
                        }
                        element.volume = number
                        video.applyVolume(element, in: self)
                    case "playbackRate":
                        // The current AVFoundation output has no reverse decoder path.
                        // It accepts every nonnegative finite rate, including zero.
                        guard number >= 0 else {
                            throw JSHostException(
                                "NotSupportedError",
                                "Negative playback rates are unavailable"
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
                return .boolean(try videoElement(receiver).preservesPitch)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                try videoElement(receiver).preservesPitch = value.isTruthy
            }
        )
        prototype.accessor(
            "currentTime",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(try videoElement(receiver).currentTime)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let time = try context.number(value)
                guard time.isFinite else { throw JSError.type("Expected a finite media time") }
                try video.seek(videoElement(receiver), to: time, in: self)
            }
        )
        prototype.method("load", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try video.load(videoElement(receiver), in: self)
            return .undefined
        }
        prototype.method("play", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return try video.play(videoElement(receiver), in: self)
        }
        prototype.method("pause", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try video.pause(videoElement(receiver), in: self)
            return .undefined
        }
        prototype.method("fastSeek", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let time = try context.number(arguments.first ?? .undefined)
            guard time.isFinite else { throw JSError.type("Expected a finite media time") }
            try video.seek(videoElement(receiver), to: time, in: self)
            return .undefined
        }
        prototype.method("canPlayType", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try mediaNode(receiver)
            return .string(VideoElement.canPlayType(try context.string(arguments.first ?? .undefined)))
        }
    }

    func installVideoPrototype(_ prototype: JSHostInterface) {
        for (name, dimension) in [("width", \CGSize.width), ("height", \CGSize.height)] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                    if let raw = node[name], let number = Double(raw), number.isFinite, number >= 0 {
                        return .number(number.rounded(.towardZero))
                    }
                    return .number(
                        try videoElement(receiver).naturalSize[keyPath: dimension].rounded(.towardZero)
                    )
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(receiver, as: .webHTMLVideoElement)
                    let value = UInt32(bitPattern: try context.int32(value))
                    node.setAttribute(name, value: String(value))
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
    }

    func makeTimeRanges(_ ranges: [ClosedRange<Double>]) throws -> JSValue {
        let object = try context.makeObject()
        object["length"] = .number(Double(ranges.count))
        for (name, endpoint) in [
            ("start", \ClosedRange<Double>.lowerBound), ("end", \ClosedRange<Double>.upperBound),
        ] {
            object.defineHostFunction(name) { [context] arguments in
                let index = try context.int32(arguments.first ?? .undefined)
                guard index >= 0, ranges.indices.contains(Int(index)) else {
                    throw JSHostException(
                        "IndexSizeError",
                        "Time range index is outside the available ranges"
                    )
                }
                return .number(ranges[Int(index)][keyPath: endpoint])
            }
        }
        return .object(object)
    }
}
