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
        package var canEnterPictureInPicture: Bool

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
            canEnterPictureInPicture: Bool = false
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
        }
    }

    /// The element the commands are for.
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
    /// Answers with the picture the video shows, as a PNG of its natural size.
    case captureFrame
}

extension Node {
    fileprivate var isMediaElement: Bool { namespace == .html && (tag == "video" || tag == "audio") }
}

extension ScriptBridge {
    /// Describes the nearest media element at or around the target of a `contextmenu` event.
    func contextMenuTarget(for target: Node) -> ContextMenuTarget? {
        guard let node = target.flatTreeElementAncestors.first(where: \.isMediaElement) else { return nil }
        return ContextMenuTarget(nodeID: ObjectIdentifier(node), kind: .media(mediaTarget(for: node)))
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
            playbackRate: timeline?.playbackRate,
            hasFrame: isVideo && video.hasFrame(for: node),
            source: isStream ? nil : source,
            canFetchSource: !isStream && source.map { !$0.hasScheme(.blob) } == true,
            canEnterFullscreen: isVideo && inDocument && fullscreen.isAvailable(in: self),
            isFullscreen: document.fullscreenElement === node,
            canEnterPictureInPicture: isVideo && inDocument && !isClosed
                && node["disablepictureinpicture"] == nil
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
                audio.applyMute(to: element)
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
            guard let timeline, rate >= 0, Float(rate).isFinite else { return nil }
            timeline.playbackRate = rate
            video.applyRate(timeline, in: self)
        case .captureFrame:
            guard node.tag == "video", let image = video.frame(for: node) else { return nil }
            return VideoFrameFile.png(of: image, naturalSize: video.element(for: node).naturalSize)
        }
        return nil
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
