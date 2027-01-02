import AVFoundation
import CoreGraphics
import DOM
import Foundation

/// Script-visible state for one HTML video element. The document media
/// coordinator owns the player and moves this state as loading progresses.
final class VideoElement {
    let node: Node
    var paused = true { didSet { if paused != oldValue { syncPseudoState() } } }
    var ended = false { didSet { if ended != oldValue { syncPseudoState() } } }
    var seeking = false { didSet { if seeking != oldValue { syncPseudoState() } } }
    var stalled = false { didSet { if stalled != oldValue { syncPseudoState() } } }
    var volumeLocked = false { didSet { if volumeLocked != oldValue { syncPseudoState() } } }
    var muted: Bool { didSet { if muted != oldValue { syncPseudoState() } } }
    var volume = 1.0
    var playbackRate = 1.0
    var defaultPlaybackRate = 1.0
    var preservesPitch = true
    var duration = Double.nan
    var currentSrc = ""
    var naturalSize = CGSize.zero
    var readyState = 0 { didSet { if readyState != oldValue { syncPseudoState() } } }
    var networkState = 0 { didSet { if networkState != oldValue { syncPseudoState() } } }
    var errorCode: Int?
    var errorMessage = ""
    var totalVideoFrames: UInt64 = 0
    /// Frame callbacks count actual presentations. Quality totals also include
    /// pictures replaced within a display interval and missed deadlines.
    var presentedVideoFrames: UInt64 = 0
    var droppedVideoFrames: UInt64 = 0
    var corruptedVideoFrames: UInt64 = 0
    var pendingSeek: Double?
    var player: (any VideoPlayback)?
    /// Pointer and keyboard state of the native control bar.
    var controls = VideoControlsInteraction()

    init(_ node: Node) {
        self.node = node
        muted = node["muted"] != nil
        syncPseudoState()
    }

    func syncPseudoState() {
        var state: MediaPlaybackPseudoState = []
        if !paused && !ended {
            state.insert(.playing)
            if readyState < 3 { state.insert(.buffering) }
        } else {
            state.insert(.paused)
        }
        if seeking { state.insert(.seeking) }
        if stalled { state.insert(.stalled) }
        if muted { state.insert(.muted) }
        if volumeLocked { state.insert(.volumeLocked) }
        node.mediaPlaybackState = state
    }

    func recordPresentedFrames(_ frames: UInt64, counts: VideoFrameCounts? = nil) {
        presentedVideoFrames &+= frames
        droppedVideoFrames = max(droppedVideoFrames, counts?.dropped ?? 0)
        let (subtotal, overflow) = presentedVideoFrames.addingReportingOverflow(droppedVideoFrames)
        let (total, exceedsLimit) = subtotal.addingReportingOverflow(counts?.coalesced ?? 0)
        totalVideoFrames = overflow || exceedsLimit ? .max : total
    }

    struct SourceKey: Equatable {
        struct Child: Equatable {
            let source: String?
            let type: String?
        }

        let ownSource: String?
        let childSources: [Child]
    }

    /// The source list is the part of the DOM that changes a selected resource.
    /// It intentionally retains raw attributes, so a relative spelling change
    /// triggers selection before the value is resolved against the document URL.
    var sourceKey: SourceKey {
        SourceKey(
            ownSource: node["src"],
            childSources: node.children.compactMap { child in
                guard child.namespace == .html, child.tag == "source" else { return nil }
                return SourceKey.Child(source: child["src"], type: child["type"])
            }
        )
    }

    struct Source: Sendable, Equatable {
        let url: URL
        let type: String?
    }

    func sourceCandidates(relativeTo base: URL) -> [Source] {
        if let source = node["src"] {
            guard !source.isEmpty, let url = Resources.resolve(source, relativeTo: base), Self.supports(url)
            else {
                return []
            }
            return [Source(url: url, type: nil)]
        }
        return node.children.compactMap { child in
            guard child.namespace == .html, child.tag == "source",
                let source = child["src"], !source.isEmpty,
                let url = Resources.resolve(source, relativeTo: base),
                Self.supports(url)
            else { return nil }
            let type = child["type"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard type?.isEmpty != false || Self.canPlayType(type ?? "") != "" else { return nil }
            return Source(url: url, type: type?.isEmpty == true ? nil : type)
        }
    }

    func sources(relativeTo base: URL) -> [URL] {
        sourceCandidates(relativeTo: base).map(\.url)
    }

    static func canPlayType(_ type: String) -> String {
        let normalized = type.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = normalized.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
        guard
            let container = pieces.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !container.isEmpty,
            container.hasPrefix("video/") || container.hasPrefix("audio/"),
            ![
                "application/vnd.apple.mpegurl", "application/x-mpegurl",
                "application/vnd.apple.mpegurl.audio",
            ]
            .contains(container),
            AVURLAsset.isPlayableExtendedMIMEType(normalized)
        else { return "" }
        let hasCodecs = pieces.dropFirst().contains { parameter in
            let normalizedParameter = String(parameter)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let hasCodecKey =
                normalizedParameter
                .split(separator: "=", maxSplits: 1)
                .first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) == "codecs"
            return hasCodecKey
        }
        return hasCodecs ? "probably" : "maybe"
    }

    private static func supports(_ url: URL) -> Bool {
        guard url.hasScheme(.http, .https, .file, .data, .blob) else {
            return false
        }
        return !["m3u8", "m3u"].contains(url.pathExtension.lowercased())
    }

    var currentTime: Double { pendingSeek ?? player?.currentTime ?? 0 }
    var buffered: [ClosedRange<Double>] { player?.buffered ?? [] }
}
