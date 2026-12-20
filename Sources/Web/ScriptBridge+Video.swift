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

    private func videoElementIfVideo(_ receiver: JSValue) throws -> VideoElement? {
        let node = try mediaNode(receiver)
        guard node.htmlInterface == .webHTMLVideoElement else { return nil }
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
                guard let element = try videoElementIfVideo(receiver) else {
                    return .boolean(name == "paused")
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
                guard let element = try videoElementIfVideo(receiver) else { return .number(0) }
                return .number(Double(name == "networkState" ? element.networkState : element.readyState))
            }
        }
        prototype.getter("currentSrc") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let element = try videoElementIfVideo(receiver) else {
                let node = try mediaNode(receiver)
                return reflectedURL(node["src"], of: node)
            }
            return .string(element.currentSrc)
        }
        prototype.getter("duration") { [weak self] receiver in
            guard let self else { return .undefined }
            let duration = try videoElementIfVideo(receiver).map(\.duration) ?? Double.nan
            return .number(duration)
        }
        prototype.getter("error") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let element = try videoElementIfVideo(receiver), let code = element.errorCode else {
                return .null
            }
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
                guard let element = try videoElementIfVideo(receiver) else {
                    return try makeTimeRanges([])
                }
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
        prototype.accessor(
            "preload",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try mediaNode(receiver)["preload"] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try mediaNode(receiver)
                node.setAttribute("preload", value: try context.string(value))
                attributeDidChange("preload", on: node)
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
                if let element = try videoElementIfVideo(receiver) { return .boolean(element.muted) }
                return .boolean(try mediaNode(receiver)["muted"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                if let element = try videoElementIfVideo(receiver) {
                    element.muted = value.isTruthy
                    try video.applyVolume(element, in: self)
                } else {
                    let node = try mediaNode(receiver)
                    if value.isTruthy {
                        node.setAttribute("muted", value: "")
                    } else {
                        node.removeAttribute("muted")
                    }
                    attributeDidChange("muted", on: node)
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
                    guard let element = try videoElementIfVideo(receiver) else {
                        return .number(1)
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
                    guard let element = try videoElementIfVideo(receiver) else {
                        if name == "volume", !(0...1).contains(number) {
                            throw JSHostException("IndexSizeError", "Volume must be between zero and one")
                        }
                        if name == "playbackRate", number < 0 {
                            throw JSHostException(
                                "NotSupportedError",
                                "Negative playback rates are unavailable"
                            )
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
                let preservesPitch = try videoElementIfVideo(receiver).map(\.preservesPitch) ?? true
                return .boolean(preservesPitch)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                if let element = try videoElementIfVideo(receiver) {
                    element.preservesPitch = value.isTruthy
                }
            }
        )
        prototype.accessor(
            "currentTime",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let currentTime =
                    try videoElementIfVideo(receiver).flatMap {
                        mediaPresentation.currentTime(for: $0.node) ?? $0.currentTime
                    } ?? 0
                return .number(currentTime)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let time = try context.number(value)
                guard time.isFinite else { throw JSError.type("Expected a finite media time") }
                if let element = try videoElementIfVideo(receiver) {
                    try video.seek(element, to: time, in: self)
                }
            }
        )
        prototype.method("load", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            if let element = try videoElementIfVideo(receiver) {
                try video.load(element, in: self)
            }
            return .undefined
        }
        prototype.method("play", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            guard let element = try videoElementIfVideo(receiver) else {
                return try audio.play(audio.element(for: mediaNode(receiver)), in: self)
            }
            if let promise = try mediaPresentation.play(node: element.node, in: self) { return promise }
            return try video.play(element, in: self)
        }
        prototype.method("pause", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            if let element = try videoElementIfVideo(receiver) {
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
            if let element = try videoElementIfVideo(receiver) {
                try video.seek(element, to: time, in: self)
            }
            return .undefined
        }
        prototype.method("canPlayType", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try mediaNode(receiver)
            return .string(VideoElement.canPlayType(try context.string(arguments.first ?? .undefined)))
        }
        ScriptAudioOutput.installMediaElement(on: prototype, in: self)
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
