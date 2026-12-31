import CoreGraphics
import DOM
import Foundation
import Graphics

/// What a press that asks for a context menu landed on, for the host to offer commands for. Only
/// values cross to the host: it names the element by identity when it sends a command back, and
/// the document looks that identity up again.
package struct ContextMenuTarget: Sendable, Equatable {
    /// A kind of target with commands of its own. Links, images, selected text and the page itself
    /// are further cases.
    package enum Kind: Sendable, Equatable {
        case media(MediaTarget)
    }

    /// The state of a video or audio element when the menu was asked for.
    package struct MediaTarget: Sendable, Equatable {
        package enum Element: Sendable, Equatable {
            case video, audio
        }

        package var element: Element
        package var paused: Bool
        package var muted: Bool
        package var loop: Bool
        package var controls: Bool
        /// Nil for an element whose rate cannot be changed.
        package var playbackRate: Double?
        /// A picture of the video has been decoded and is what the element shows.
        package var hasFrame: Bool
        /// The resolved address of the chosen source, or of the one that would be chosen.
        package var source: URL?
        /// The address names a resource that a new request returns. Addresses of script-made
        /// objects and of streams do not.
        package var canFetchSource: Bool
        package var canEnterFullscreen: Bool
        package var isFullscreen: Bool
        /// A request for picture in picture would be granted: the page has not turned it off for
        /// the element, and the size of the picture is known.
        package var canEnterPictureInPicture: Bool
        package var isInPictureInPicture: Bool

        package init(
            element: Element,
            paused: Bool = true,
            muted: Bool = false,
            loop: Bool = false,
            controls: Bool = false,
            playbackRate: Double? = 1,
            hasFrame: Bool = false,
            source: URL? = nil,
            canFetchSource: Bool = false,
            canEnterFullscreen: Bool = false,
            isFullscreen: Bool = false,
            canEnterPictureInPicture: Bool = false,
            isInPictureInPicture: Bool = false
        ) {
            self.element = element
            self.paused = paused
            self.muted = muted
            self.loop = loop
            self.controls = controls
            self.playbackRate = playbackRate
            self.hasFrame = hasFrame
            self.source = source
            self.canFetchSource = canFetchSource
            self.canEnterFullscreen = canEnterFullscreen
            self.isFullscreen = isFullscreen
            self.canEnterPictureInPicture = canEnterPictureInPicture
            self.isInPictureInPicture = isInPictureInPicture
        }
    }

    /// The document the element is in, which can be one in a frame, and the element the commands
    /// are for.
    package let documentID: ObjectIdentifier
    package let nodeID: ObjectIdentifier
    package let kind: Kind
}

/// A media operation the host asks for on behalf of the user. Each one does what the matching
/// script member does.
package enum MediaCommand: Sendable, Equatable {
    case togglePlayback
    case toggleMute
    case toggleLoop
    case toggleControls
    case setPlaybackRate(Double)
    /// Requests or exits picture in picture, as `requestPictureInPicture()` and
    /// `exitPictureInPicture()` do.
    case setPictureInPicture(Bool)
    /// The window that shows the picture-in-picture video has this content size in CSS pixels.
    case resizePictureInPicture(width: Double, height: Double)
    /// Answers with the picture the video shows, as a PNG of its natural size.
    case captureFrame

    /// The user chose the command, which counts as user activation. A report from the host's
    /// window does not.
    var isUserChoice: Bool {
        if case .resizePictureInPicture = self { false } else { true }
    }
}

/// The document's picture-in-picture element changed, by script or by a host command. The host
/// shows the picture in a window of its own and tells the document when the user closes it.
package enum PictureInPictureChange: Sendable {
    case entered(PictureInPictureSource)
    /// The document with this identity has no picture-in-picture element any more.
    case left(ObjectIdentifier)
}

/// What the host needs to show a video apart from its page.
package struct PictureInPictureSource: Sendable {
    package let documentID: ObjectIdentifier
    package let nodeID: ObjectIdentifier
    package let naturalSize: CGSize
    /// The content size the document's `PictureInPictureWindow` has, for the window to open at.
    package let windowSize: CGSize
    /// The decoded picture to show now. It is the source the page paints from, so sampling it
    /// leaves playback alone.
    package let frames: VideoFrameProvider

    package init(
        documentID: ObjectIdentifier,
        nodeID: ObjectIdentifier,
        naturalSize: CGSize,
        windowSize: CGSize? = nil,
        frames: @escaping VideoFrameProvider
    ) {
        self.documentID = documentID
        self.nodeID = nodeID
        self.naturalSize = naturalSize
        self.windowSize = windowSize ?? Self.initialWindowSize(for: naturalSize)
        self.frames = frames
    }
}

extension PictureInPictureSource {
    /// The widest a picture opens at.
    package static let initialWidth: CGFloat = 400

    /// The content size a picture-in-picture window opens at: the shape of the video, no wider
    /// than `initialWidth` and no larger than the video.
    package static func initialWindowSize(for naturalSize: CGSize) -> CGSize {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return CGSize(width: 300, height: 150) }
        let width = min(initialWidth, naturalSize.width)
        return CGSize(width: width, height: (width * naturalSize.height / naturalSize.width).rounded())
    }
}

extension Node {
    fileprivate var isMediaElement: Bool { namespace == .html && (tag == "video" || tag == "audio") }

    /// Whether the element is content, or holds any: it is a link or in one, an image or another
    /// replaced element, a form control, or text sits somewhere inside it. An element with none
    /// of these over a video is part of a player, such as a click shield or a shade. A container
    /// of page content counts as content in its empty stretches too, so a video that is only a
    /// backdrop never takes the menu from the page laid over it.
    fileprivate var holdsContent: Bool {
        if flatTreeElementAncestors.contains(where: { $0.tag == "a" && $0["href"] != nil }) { return true }
        if isContentItself { return true }
        return flatTreeDescendants.contains { $0.isContentItself }
    }

    private var isContentItself: Bool {
        if isText { return data.contains { !$0.isWhitespace } }
        guard isElement else { return false }
        if namespace == .svg { return true }
        let content: Set<String> = [
            "img", "picture", "canvas", "svg", "iframe", "object", "embed", "input", "button", "select",
            "textarea", "meter", "progress",
        ]
        if namespace == .html, content.contains(tag) { return true }
        return tag == "a" && self["href"] != nil
    }
}

extension ScriptBridge {
    /// Describes the media element a `contextmenu` event is for: the nearest one at or around its
    /// target, or else the one painted under the pointer below a page's own player parts.
    /// `stack` gives the elements under the pointer from the top down. A video that is only a
    /// backdrop is no target: content of its own above it at the pointer keeps the menu its own.
    func contextMenuTarget(for target: Node, under stack: () -> [Node] = { [] }) -> ContextMenuTarget? {
        func covered() -> Node? {
            for node in stack() {
                if node.isMediaElement { return node }
                if node.holdsContent { return nil }
            }
            return nil
        }
        guard let node = target.flatTreeElementAncestors.first(where: \.isMediaElement) ?? covered()
        else { return nil }
        return ContextMenuTarget(
            documentID: ObjectIdentifier(document),
            nodeID: ObjectIdentifier(node),
            kind: .media(mediaTarget(for: node))
        )
    }

    /// The element state with a timeline: every video, and an audio element that plays a stream.
    private func timeline(of node: Node) -> VideoElement? {
        node.tag == "video" || mediaPresentation.isBound(to: node) ? video.element(for: node) : nil
    }

    private func mediaTarget(for node: Node) -> ContextMenuTarget.MediaTarget {
        let isVideo = node.tag == "video"
        let isStream = mediaPresentation.isBound(to: node)
        let base = documentBaseURL.flatMap { URL(string: $0.href) } ?? location.url
        let timeline = timeline(of: node)
        let source: URL?
        if let timeline {
            source = URL(string: timeline.currentSrc) ?? timeline.sources(relativeTo: base).first
        } else {
            let raw = audio.element(for: node).source
            source = raw.isEmpty ? nil : Resources.resolve(raw, relativeTo: base)
        }
        let inDocument = node.root(composed: true) === document
        return ContextMenuTarget.MediaTarget(
            element: isVideo ? .video : .audio,
            paused: timeline?.paused ?? audio.element(for: node).paused,
            muted: timeline?.muted ?? audio.element(for: node).muted,
            loop: node["loop"] != nil,
            controls: node["controls"] != nil,
            playbackRate: timeline?.playbackRate ?? (isVideo ? nil : audio.element(for: node).playbackRate),
            hasFrame: isVideo && video.hasFrame(for: node),
            source: isStream ? nil : source,
            canFetchSource: !isStream && source.map { !$0.hasScheme(.blob) } == true,
            canEnterFullscreen: isVideo && inDocument && fullscreen.isAvailable(in: self),
            isFullscreen: document.fullscreenElement === node,
            canEnterPictureInPicture: isVideo && inDocument && canEnterPictureInPicture(node),
            isInPictureInPicture: pictureInPictureElement === node
        )
    }

    /// Runs a host command on a media element as the matching script member would. The input path
    /// has already supplied user activation. Only `captureFrame` answers with data.
    func performMediaCommand(_ command: MediaCommand, on node: Node) throws -> Data? {
        guard node.isMediaElement else { return nil }
        let timeline = timeline(of: node)
        switch command {
        case .togglePlayback:
            if let timeline {
                if timeline.paused {
                    if try mediaPresentation.play(node: node, in: self) == nil {
                        _ = try video.play(timeline, in: self)
                    }
                } else if !(try mediaPresentation.pause(node: node, in: self)) {
                    try video.pause(timeline, in: self)
                }
            } else {
                let element = audio.element(for: node)
                if element.paused {
                    _ = try audio.play(element, in: self)
                } else {
                    try audio.pause(element, in: self)
                }
            }
        case .toggleMute:
            if let timeline {
                timeline.muted.toggle()
                try video.applyVolume(timeline, in: self)
            } else {
                let element = audio.element(for: node)
                element.muted.toggle()
                audio.applyVolume(element, in: self)
            }
        case .toggleLoop, .toggleControls:
            let name = command == .toggleLoop ? "loop" : "controls"
            if node[name] == nil {
                node.setAttribute(name, value: "")
            } else {
                node.removeAttribute(name)
            }
            attributeDidChange(name, on: node)
        case .setPlaybackRate(let rate):
            // Both native clocks take a Float rate and decode forward.
            guard rate >= 0, Float(rate).isFinite else { return nil }
            if let timeline {
                timeline.playbackRate = rate
                video.applyRate(timeline, in: self)
            } else if node.tag == "audio" {
                let element = audio.element(for: node)
                element.playbackRate = rate
                audio.applyRate(element, in: self)
            }
        case .setPictureInPicture(let shown):
            guard node.tag == "video" else { return nil }
            if shown {
                // A request the page or the state of the video refuses changes nothing.
                _ = try? enterPictureInPicture(node)
            } else if pictureInPictureElement === node {
                try leavePictureInPicture()
            }
        case .resizePictureInPicture(let width, let height):
            if pictureInPictureElement === node {
                try resizePictureInPictureWindow(width: width, height: height)
            }
        case .captureFrame:
            guard node.tag == "video", let image = video.frame(for: node) else { return nil }
            return VideoFrameFile.png(of: image, naturalSize: video.element(for: node).naturalSize)
        }
        return nil
    }
}

extension ScriptBridge {
    /// The picture-in-picture element as the host shows it, with the identity of what decodes its
    /// pictures so that a new source is noticed.
    func pictureInPictureSource() -> (source: PictureInPictureSource, decoder: ObjectIdentifier?)? {
        guard let node = pictureInPictureElement else { return nil }
        let size = video.element(for: node).naturalSize
        let frames =
            mediaPresentation.image(for: node)?.videoFrame ?? video.image(for: node, poster: nil)?.videoFrame
        let window = pipWindowObject?.hostState as? ScriptPictureInPictureWindow
        return (
            PictureInPictureSource(
                documentID: ObjectIdentifier(document),
                nodeID: ObjectIdentifier(node),
                naturalSize: size.width > 0 && size.height > 0 ? size : CGSize(width: 300, height: 150),
                windowSize: window.map { CGSize(width: $0.width, height: $0.height) },
                frames: frames ?? { _ in (nil, false) }
            ),
            video.decoderID(for: node)
        )
    }
}

/// A decoded picture as a file.
enum VideoFrameFile {
    /// The picture as a PNG with one pixel for each CSS pixel of the video's natural size. A decoder
    /// can deliver pictures of another size, such as for pixels that are not square.
    static func png(of image: CGImage, naturalSize: CGSize) -> Data? {
        let width = Int(naturalSize.width.rounded(.towardZero))
        let height = Int(naturalSize.height.rounded(.towardZero))
        var picture = image
        if width > 0, height > 0, width != image.width || height != image.height {
            guard
                let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return nil }
            picture = scaled
        }
        return CanvasBitmap.encode(picture, mimeType: "image/png", quality: nil)?.data
    }
}
