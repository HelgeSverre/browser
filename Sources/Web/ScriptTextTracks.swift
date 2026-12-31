import DOM
import Foundation
import JavaScript
import Networking

/// WebVTT region scroll behavior (`ScrollSetting`, WebVTT §7.2).
enum VTTRegionScroll: String, Sendable, Equatable {
    case none = ""
    case up = "up"
}

/// Parsed WebVTT `REGION` header entry before wrapping as a JS `VTTRegion`.
struct ParsedVTTRegion: Sendable, Equatable {
    var id: String = ""
    var width: Double = 100
    var lines: UInt32 = 3
    var regionAnchorX: Double = 0
    var regionAnchorY: Double = 100
    var viewportAnchorX: Double = 0
    var viewportAnchorY: Double = 100
    var scroll: VTTRegionScroll = .none
}

/// Parsed WebVTT cue entry before wrapping as a JS `VTTCue`.
struct ParsedVTTCue: Sendable, Equatable {
    var id: String = ""
    var startTime: Double
    var endTime: Double
    var text: String
    var regionIndex: Int?
    var vertical: String = ""
    var snapToLines: Bool = true
    var line: Double?
    var lineAlign: String = "start"
    var position: Double?
    var positionAlign: String = "auto"
    var size: Double = 100
    var align: String = "center"
}

/// Parsed WebVTT document containing header regions and cues.
struct ParsedWebVTT: Sendable, Equatable {
    var regions: [ParsedVTTRegion]
    var cues: [ParsedVTTCue]
}

/// WebVTT parser covering standard header, `REGION` header blocks, `NOTE`/`STYLE` skipping,
/// cue IDs, `HH:MM:SS.mmm` and `MM:SS.mmm` timestamps, cue settings, and multiline payloads.
enum WebVTTParser {
    static func parse(_ input: String) -> [ParsedVTTCue] {
        parseDocument(input).cues
    }

    static func parseDocument(_ input: String) -> ParsedWebVTT {
        var text = input
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first, isSignature(first) else {
            return ParsedWebVTT(regions: [], cues: [])
        }

        var index = 1
        // Skip optional header continuation lines until first blank line.
        while index < lines.count && !lines[index].isEmpty {
            index += 1
        }

        var regions: [ParsedVTTRegion] = []
        var regionIndexByID: [String: Int] = [:]
        var cues: [ParsedVTTCue] = []
        var seenCue = false

        while index < lines.count {
            while index < lines.count && lines[index].isEmpty { index += 1 }
            guard index < lines.count else { break }

            let blockStart = index
            while index < lines.count && !lines[index].isEmpty { index += 1 }
            let block = lines[blockStart..<index]
            guard let head = block.first else { continue }

            // Skip NOTE and STYLE blocks.
            if head == "NOTE" || head.hasPrefix("NOTE ") || head.hasPrefix("NOTE\t")
                || isKeywordHeader(head, keyword: "STYLE")
            {
                continue
            }

            // Parse REGION blocks only before the first cue (WebVTT §6.1).
            if isKeywordHeader(head, keyword: "REGION") {
                if !seenCue, let region = parseRegionBlock(lines[(blockStart + 1)..<index]),
                    !region.id.isEmpty
                {
                    if let existing = regionIndexByID[region.id] {
                        regions[existing] = region
                    } else {
                        regionIndexByID[region.id] = regions.count
                        regions.append(region)
                    }
                }
                continue
            }

            var cueID = ""
            var timingLineIndex = blockStart
            if !head.contains("-->") {
                guard blockStart + 1 < index else { continue }
                cueID = head
                timingLineIndex = blockStart + 1
            }

            let timingLine = lines[timingLineIndex]
            guard let parsedTiming = parseTimingLine(timingLine) else { continue }
            seenCue = true

            let payloadLines = lines[(timingLineIndex + 1)..<index]
            let payload = payloadLines.joined(separator: "\n")
            var cue = ParsedVTTCue(
                id: cueID,
                startTime: parsedTiming.start,
                endTime: parsedTiming.end,
                text: payload
            )
            applySettings(parsedTiming.settings, regions: regionIndexByID, to: &cue)
            cues.append(cue)
        }
        return ParsedWebVTT(regions: regions, cues: cues)
    }

    private static func isKeywordHeader(_ line: String, keyword: String) -> Bool {
        guard line.hasPrefix(keyword) else { return false }
        let suffix = line[line.index(line.startIndex, offsetBy: keyword.count)...]
        return suffix.allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func parseRegionBlock(_ lines: ArraySlice<String>) -> ParsedVTTRegion? {
        var region = ParsedVTTRegion()
        for line in lines {
            if line.contains("-->") { return nil }
            for token in line.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                guard let colon = token.firstIndex(of: ":") else { continue }
                let key = token[..<colon]
                let value = token[token.index(after: colon)...]
                guard !key.isEmpty, !value.isEmpty else { continue }
                switch key {
                case "id":
                    region.id = String(value)
                case "width":
                    if let pct = parsePercentage(value) {
                        region.width = pct
                    }
                case "lines":
                    if value.allSatisfy({ $0.isASCII && $0.isNumber }),
                        let count = UInt32(value)
                    {
                        region.lines = count
                    }
                case "regionanchor":
                    if let (x, y) = parseAnchorPair(value) {
                        region.regionAnchorX = x
                        region.regionAnchorY = y
                    }
                case "viewportanchor":
                    if let (x, y) = parseAnchorPair(value) {
                        region.viewportAnchorX = x
                        region.viewportAnchorY = y
                    }
                case "scroll":
                    if value == "up" {
                        region.scroll = .up
                    }
                default:
                    break
                }
            }
        }
        return region
    }

    private static func parseAnchorPair(_ value: Substring) -> (Double, Double)? {
        let parts = value.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
            let x = parsePercentage(parts[0]),
            let y = parsePercentage(parts[1])
        else { return nil }
        return (x, y)
    }

    private static func parsePercentage(_ value: Substring) -> Double? {
        guard value.hasSuffix("%") else { return nil }
        let body = value.dropLast()
        guard !body.isEmpty else { return nil }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            guard !parts[0].isEmpty, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
        case 2:
            guard !parts[0].isEmpty, !parts[1].isEmpty,
                parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                parts[1].allSatisfy({ $0.isASCII && $0.isNumber })
            else { return nil }
        default:
            return nil
        }
        guard let number = Double(body), number.isFinite, (0...100).contains(number) else {
            return nil
        }
        return number
    }

    private static func isSignature(_ line: String) -> Bool {
        if line == "WEBVTT" { return true }
        guard line.hasPrefix("WEBVTT") else { return false }
        let next = line[line.index(line.startIndex, offsetBy: 6)]
        return next == " " || next == "\t"
    }

    private static func parseTimingLine(_ line: String) -> (start: Double, end: Double, settings: Substring)?
    {
        guard let arrow = line.range(of: "-->") else { return nil }
        let startToken = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
        guard let start = parseTimestamp(startToken) else { return nil }
        let after = line[arrow.upperBound...].drop { $0 == " " || $0 == "\t" }
        let endEnd = after.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? after.endIndex
        let endToken = String(after[..<endEnd])
        guard let end = parseTimestamp(endToken) else { return nil }
        let settings = after[endEnd...]
        return (start, end, settings)
    }

    private static func parseTimestamp(_ text: String) -> Double? {
        let dotParts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard dotParts.count == 2, dotParts[1].count == 3,
            let millis = Int(dotParts[1]), (0...999).contains(millis)
        else { return nil }
        let timeParts = dotParts[0].split(separator: ":", omittingEmptySubsequences: false)
        let hours: Int
        let minutes: Int
        let seconds: Int
        switch timeParts.count {
        case 2:
            guard timeParts[0].count == 2, timeParts[1].count == 2,
                let m = Int(timeParts[0]), let s = Int(timeParts[1])
            else { return nil }
            hours = 0
            minutes = m
            seconds = s
        case 3:
            guard timeParts[0].count >= 2, timeParts[1].count == 2, timeParts[2].count == 2,
                let h = Int(timeParts[0]), let m = Int(timeParts[1]), let s = Int(timeParts[2])
            else { return nil }
            hours = h
            minutes = m
            seconds = s
        default:
            return nil
        }
        guard (0...59).contains(minutes), (0...59).contains(seconds) else { return nil }
        return Double(hours * 3600 + minutes * 60 + seconds) + Double(millis) / 1000.0
    }

    private static func applySettings(
        _ settings: Substring,
        regions: [String: Int],
        to cue: inout ParsedVTTCue
    ) {
        for token in settings.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            guard let colon = token.firstIndex(of: ":") else { continue }
            let key = token[..<colon]
            let value = String(token[token.index(after: colon)...])
            switch key {
            case "region":
                cue.regionIndex = regions[value]
            case "vertical":
                if value == "rl" || value == "lr" { cue.vertical = value }
            case "line":
                let parts = value.split(separator: ",", maxSplits: 1)
                let numPart = String(parts[0])
                if numPart.hasSuffix("%") {
                    if let pct = Double(numPart.dropLast()), (0...100).contains(pct) {
                        cue.line = pct
                        cue.snapToLines = false
                    }
                } else if let line = Double(numPart), line.isFinite {
                    cue.line = line
                    cue.snapToLines = true
                }
                if parts.count == 2, ["start", "center", "end"].contains(String(parts[1])) {
                    cue.lineAlign = String(parts[1])
                }
            case "position":
                let parts = value.split(separator: ",", maxSplits: 1)
                let numPart = String(parts[0])
                if numPart.hasSuffix("%"), let pct = Double(numPart.dropLast()), (0...100).contains(pct) {
                    cue.position = pct
                }
                if parts.count == 2,
                    ["line-left", "center", "line-right"].contains(String(parts[1]))
                {
                    cue.positionAlign = String(parts[1])
                }
            case "size":
                if value.hasSuffix("%"), let pct = Double(value.dropLast()), (0...100).contains(pct) {
                    cue.size = pct
                }
            case "align":
                if ["start", "center", "end", "left", "right"].contains(value) {
                    cue.align = value
                }
            default:
                break
            }
        }
        // WebVTT §6.2: non-horizontal writing direction, explicit line, or non-100% size drops region.
        if !cue.vertical.isEmpty || cue.line != nil || cue.size != 100 {
            cue.regionIndex = nil
        }
    }
}

/// Host state for `VTTRegion` (WebVTT §7.2).
final class ScriptVTTRegion {
    weak var object: JSObject?
    var id: String = ""
    var width: Double = 100
    var lines: UInt32 = 3
    var regionAnchorX: Double = 0
    var regionAnchorY: Double = 100
    var viewportAnchorX: Double = 0
    var viewportAnchorY: Double = 100
    var scroll: VTTRegionScroll = .none

    init() {}

    init(parsed: ParsedVTTRegion) {
        self.id = parsed.id
        self.width = parsed.width
        self.lines = parsed.lines
        self.regionAnchorX = parsed.regionAnchorX
        self.regionAnchorY = parsed.regionAnchorY
        self.viewportAnchorX = parsed.viewportAnchorX
        self.viewportAnchorY = parsed.viewportAnchorY
        self.scroll = parsed.scroll
    }
}

/// Host state for `TextTrackCue` and `VTTCue`.
final class ScriptTextTrackCue: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var object: JSObject?
    weak var track: ScriptTextTrack?
    var regionObject: JSObject?
    var id: String = ""
    var startTime: Double
    var endTime: Double
    var pauseOnExit: Bool = false
    var text: String
    var vertical: String = ""
    var snapToLines: Bool = true
    var line: Double?
    var lineAlign: String = "start"
    var position: Double?
    var positionAlign: String = "auto"
    var size: Double = 100
    var align: String = "center"
    var isActive: Bool = false

    init(
        startTime: Double,
        endTime: Double,
        text: String,
        events: EventInterfaces
    ) {
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        if let regionObject { graph.visit(.object(regionObject)) }
    }

    func releaseReferences() {
        listeners.removeAll()
        regionObject = nil
    }

    func matches(time: Double) -> Bool {
        startTime <= time && time < endTime
    }
}

/// Host state for `TextTrackCueList` (snapshot or live view of a track's cues or active cues).
final class ScriptTextTrackCueList {
    weak var track: ScriptTextTrack?
    let activeOnly: Bool

    init(track: ScriptTextTrack, activeOnly: Bool) {
        self.track = track
        self.activeOnly = activeOnly
    }

    var cues: [ScriptTextTrackCue] {
        guard let track else { return [] }
        return activeOnly ? track.activeCueStates : track.cues
    }
}

/// Host state for `TextTrack`.
final class ScriptTextTrack: ScriptEventTarget {
    static let validKinds: Set<String> = [
        "subtitles", "captions", "descriptions", "chapters", "metadata",
    ]
    static let validModes: Set<String> = ["disabled", "hidden", "showing"]

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var object: JSObject?
    weak var list: ScriptTextTrackList?
    let kind: String
    let label: String
    let language: String
    let id: String
    var mode: String
    var cues: [ScriptTextTrackCue] = []
    var activeCueStates: [ScriptTextTrackCue] = []
    var cueListObject: JSObject?
    var activeCueListObject: JSObject?

    init(
        kind: String,
        label: String,
        language: String,
        id: String = "",
        mode: String = "disabled",
        events: EventInterfaces
    ) {
        self.kind = kind
        self.label = label
        self.language = language
        self.id = id
        self.mode = mode
        self.listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        if let cueListObject { graph.visit(.object(cueListObject)) }
        if let activeCueListObject { graph.visit(.object(activeCueListObject)) }
        for cue in cues {
            if let cueObj = cue.object { graph.visit(.object(cueObj)) }
        }
    }

    func releaseReferences() {
        listeners.removeAll()
        cueListObject = nil
        activeCueListObject = nil
        cues.removeAll()
        activeCueStates.removeAll()
    }

    func insertCue(_ cue: ScriptTextTrackCue) {
        if let previous = cue.track, previous !== self {
            previous.removeCue(cue)
        }
        cue.track = self
        // HTML §4.8.11.12.1: sort by start time ascending, then end time descending.
        let index =
            cues.firstIndex { existing in
                cue.startTime < existing.startTime
                    || (cue.startTime == existing.startTime && cue.endTime > existing.endTime)
            } ?? cues.endIndex
        cues.insert(cue, at: index)
    }

    @discardableResult
    func removeCue(_ cue: ScriptTextTrackCue) -> Bool {
        guard let index = cues.firstIndex(where: { $0 === cue }) else { return false }
        cues.remove(at: index)
        activeCueStates.removeAll { $0 === cue }
        cue.track = nil
        cue.isActive = false
        return true
    }

    var carriesCaptions: Bool { kind == "subtitles" || kind == "captions" }

    var isShowingCaptions: Bool { mode == "showing" && carriesCaptions }
}

/// Host state for `TextTrackList`.
final class ScriptTextTrackList: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var object: JSObject?
    weak var mediaNode: Node?
    var tracks: [ScriptTextTrack] = []

    init(mediaNode: Node, events: EventInterfaces) {
        self.mediaNode = mediaNode
        self.listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        for track in tracks {
            if let obj = track.object { graph.visit(.object(obj)) }
        }
    }

    func releaseReferences() {
        listeners.removeAll()
        tracks.removeAll()
    }
}

/// Realm-owned controller for `TextTrackList`, `TextTrack`, `TextTrackCue`, `VTTCue`,
/// `TextTrackCueList`, `<track>` elements, and WebVTT loading/activation.
final class ScriptTextTracks {
    private enum TrackLoadEvent: Sendable {
        case start(String)
        case loaded(String)
        case failed
    }

    private final class TrackElementState {
        weak var node: Node?
        var readyState: Int = 0
        var trackState: ScriptTextTrack
        var loadedSource: String?
        var loadTask: Task<Void, Never>?
        var generation: UInt64 = 0

        init(node: Node, trackState: ScriptTextTrack) {
            self.node = node
            self.trackState = trackState
        }
    }

    private var inbox = DocumentInbox<(id: ObjectIdentifier, generation: UInt64, event: TrackLoadEvent)>()
    private var trackLists: [ObjectIdentifier: ScriptTextTrackList] = [:]
    private var trackElements: [ObjectIdentifier: TrackElementState] = [:]
    private var retainedTrackObjects: [ObjectIdentifier: JSObject] = [:]
    private var retainedCueObjects: [ObjectIdentifier: JSObject] = [:]
    private var retainedListObjects: [ObjectIdentifier: JSObject] = [:]
    private var registeredDocuments = false
    private var isInstalled = false

    private(set) var textTrackCuePrototype: JSObject?
    private(set) var vttCuePrototype: JSObject?
    private(set) var vttRegionPrototype: JSObject?
    private(set) var textTrackCueListPrototype: JSObject?
    private(set) var textTrackPrototype: JSObject?
    private(set) var textTrackListPrototype: JSObject?

    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation) -> Bool {
        inbox.observe { wake.yield() }
        return trackElements.values.contains { $0.loadTask != nil }
    }

    func installLazy(in bridge: ScriptBridge) {
        bridge.context.defineLazyGlobals(schema: LazyWebAPIs.textTracks) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            self.install(in: bridge)
        }
    }

    func install(in bridge: ScriptBridge) {
        guard !isInstalled else { return }
        isInstalled = true
        let context = bridge.context
        let events = bridge.events

        let cueBase = context.installHostInterface(
            "TextTrackCue",
            inheriting: events.targetPrototype
        ) { interface in
            interface.getter("track") { receiver in
                let cue = try Self.requireCue(receiver)
                return cue.track?.object.map(JSValue.object) ?? .null
            }
            interface.accessor(
                "id",
                get: { .string(try Self.requireCue($0).id) },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    try Self.requireCue(receiver).id = try context.string(value)
                }
            )
            interface.accessor(
                "startTime",
                get: { .number(try Self.requireCue($0).startTime) },
                set: { [weak self, weak bridge] receiver, value in
                    guard let self, let bridge else { return }
                    let cue = try Self.requireCue(receiver)
                    let time = try bridge.context.number(value)
                    guard time.isFinite else { throw JSError.type("startTime must be finite") }
                    cue.startTime = time
                    if let track = cue.track {
                        try self.refreshTrackIfAttached(track, in: bridge)
                    }
                }
            )
            interface.accessor(
                "endTime",
                get: { .number(try Self.requireCue($0).endTime) },
                set: { [weak self, weak bridge] receiver, value in
                    guard let self, let bridge else { return }
                    let cue = try Self.requireCue(receiver)
                    let time = try bridge.context.number(value)
                    guard time.isFinite else { throw JSError.type("endTime must be finite") }
                    cue.endTime = time
                    if let track = cue.track {
                        try self.refreshTrackIfAttached(track, in: bridge)
                    }
                }
            )
            interface.accessor(
                "pauseOnExit",
                get: { .boolean(try Self.requireCue($0).pauseOnExit) },
                set: { receiver, value in
                    try Self.requireCue(receiver).pauseOnExit = value.isTruthy
                }
            )
            for type in ["enter", "exit"] {
                interface.accessor(
                    "on" + type,
                    get: { receiver in
                        let cue = try Self.requireCue(receiver)
                        return cue.listeners.handler(type, on: cue.target)
                    },
                    set: { receiver, value in
                        let cue = try Self.requireCue(receiver)
                        cue.listeners.setHandler(type, on: cue.target, to: value)
                    }
                )
            }
        }
        self.textTrackCuePrototype = cueBase

        let vttCueInterface = context.installHostInterface(
            "VTTCue",
            length: 3,
            inheriting: cueBase
        ) { [weak bridge] object, arguments in
            guard let bridge else { throw JSError.host("Context closed") }
            guard arguments.count >= 3 else {
                throw JSError.type("VTTCue constructor requires 3 arguments")
            }
            let start = try bridge.context.number(arguments[0])
            let end = try bridge.context.number(arguments[1])
            guard start.isFinite, end.isFinite else {
                throw JSError.type("VTTCue startTime and endTime must be finite")
            }
            let text = try bridge.context.string(arguments[2])
            let state = ScriptTextTrackCue(
                startTime: start,
                endTime: end,
                text: text,
                events: bridge.events
            )
            state.object = object
            object.hostState = state
        }
        vttCueInterface.accessor(
            "text",
            get: { .string(try Self.requireCue($0).text) },
            set: { [weak self, weak bridge] receiver, value in
                guard let self, let bridge else { return }
                let cue = try Self.requireCue(receiver)
                cue.text = try bridge.context.string(value)
                if cue.track?.isShowingCaptions == true { bridge.needsPaint = true }
                _ = self
            }
        )
        vttCueInterface.accessor(
            "region",
            get: { receiver in
                let cue = try Self.requireCue(receiver)
                return cue.regionObject.map(JSValue.object) ?? .null
            },
            set: { receiver, value in
                let cue = try Self.requireCue(receiver)
                switch value {
                case .null, .undefined:
                    cue.regionObject = nil
                case .object(let object) where object.hostState is ScriptVTTRegion:
                    cue.regionObject = object
                default:
                    throw JSError.type("VTTCue.region must be a VTTRegion or null")
                }
            }
        )
        vttCueInterface.accessor(
            "vertical",
            get: { .string(try Self.requireCue($0).vertical) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                let v = try context.string(value)
                guard v == "" || v == "rl" || v == "lr" else {
                    throw JSError.type("Invalid VTTCue vertical setting")
                }
                cue.vertical = v
            }
        )
        vttCueInterface.accessor(
            "snapToLines",
            get: { .boolean(try Self.requireCue($0).snapToLines) },
            set: { receiver, value in
                try Self.requireCue(receiver).snapToLines = value.isTruthy
            }
        )
        vttCueInterface.accessor(
            "line",
            get: {
                let cue = try Self.requireCue($0)
                return cue.line.map(JSValue.number) ?? .string("auto")
            },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                if case .string("auto") = value {
                    cue.line = nil
                } else {
                    let n = try context.number(value)
                    guard n.isFinite else { throw JSError.type("Invalid VTTCue line") }
                    cue.line = n
                }
            }
        )
        vttCueInterface.accessor(
            "lineAlign",
            get: { .string(try Self.requireCue($0).lineAlign) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                let v = try context.string(value)
                guard ["start", "center", "end"].contains(v) else {
                    throw JSError.type("Invalid VTTCue lineAlign")
                }
                cue.lineAlign = v
            }
        )
        vttCueInterface.accessor(
            "position",
            get: {
                let cue = try Self.requireCue($0)
                return cue.position.map(JSValue.number) ?? .string("auto")
            },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                if case .string("auto") = value {
                    cue.position = nil
                } else {
                    let n = try context.number(value)
                    guard n.isFinite, (0...100).contains(n) else {
                        throw JSHostException("IndexSizeError", "VTTCue position must be between 0 and 100")
                    }
                    cue.position = n
                }
            }
        )
        vttCueInterface.accessor(
            "positionAlign",
            get: { .string(try Self.requireCue($0).positionAlign) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                let v = try context.string(value)
                guard ["line-left", "center", "line-right", "auto"].contains(v) else {
                    throw JSError.type("Invalid VTTCue positionAlign")
                }
                cue.positionAlign = v
            }
        )
        vttCueInterface.accessor(
            "size",
            get: { .number(try Self.requireCue($0).size) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                let n = try context.number(value)
                guard n.isFinite, (0...100).contains(n) else {
                    throw JSHostException("IndexSizeError", "VTTCue size must be between 0 and 100")
                }
                cue.size = n
            }
        )
        vttCueInterface.accessor(
            "align",
            get: { .string(try Self.requireCue($0).align) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let cue = try Self.requireCue(receiver)
                let v = try context.string(value)
                guard ["start", "center", "end", "left", "right"].contains(v) else {
                    throw JSError.type("Invalid VTTCue align")
                }
                cue.align = v
            }
        )
        vttCueInterface.method("getCueAsHTML", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .null }
            let cue = try Self.requireCue(receiver)
            let fragment = WebVTTCueText.fragment(parsing: cue.text, document: bridge.document)
            return bridge.wrapNewNode(fragment)
        }
        self.vttCuePrototype = vttCueInterface.prototype

        let vttRegionInterface = context.installHostInterface("VTTRegion", length: 0) { object, _ in
            let state = ScriptVTTRegion()
            state.object = object
            object.hostState = state
        }
        vttRegionInterface.accessor(
            "id",
            get: { .string(try Self.requireRegion($0).id) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                try Self.requireRegion(receiver).id = try context.string(value)
            }
        )
        vttRegionInterface.accessor(
            "width",
            get: { .number(try Self.requireRegion($0).width) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                region.width = try Self.validateRegionPercentage(value, name: "width", in: context)
            }
        )
        vttRegionInterface.accessor(
            "lines",
            get: { .number(Double(try Self.requireRegion($0).lines)) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                region.lines = UInt32(bitPattern: try context.int32(value))
            }
        )
        vttRegionInterface.accessor(
            "regionAnchorX",
            get: { .number(try Self.requireRegion($0).regionAnchorX) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                region.regionAnchorX = try Self.validateRegionPercentage(
                    value,
                    name: "regionAnchorX",
                    in: context
                )
            }
        )
        vttRegionInterface.accessor(
            "regionAnchorY",
            get: { .number(try Self.requireRegion($0).regionAnchorY) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                region.regionAnchorY = try Self.validateRegionPercentage(
                    value,
                    name: "regionAnchorY",
                    in: context
                )
            }
        )
        vttRegionInterface.accessor(
            "viewportAnchorX",
            get: { .number(try Self.requireRegion($0).viewportAnchorX) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                region.viewportAnchorX = try Self.validateRegionPercentage(
                    value,
                    name: "viewportAnchorX",
                    in: context
                )
            }
        )
        vttRegionInterface.accessor(
            "viewportAnchorY",
            get: { .number(try Self.requireRegion($0).viewportAnchorY) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                region.viewportAnchorY = try Self.validateRegionPercentage(
                    value,
                    name: "viewportAnchorY",
                    in: context
                )
            }
        )
        vttRegionInterface.accessor(
            "scroll",
            get: { .string(try Self.requireRegion($0).scroll.rawValue) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let region = try Self.requireRegion(receiver)
                guard let scroll = VTTRegionScroll(rawValue: try context.string(value)) else { return }
                region.scroll = scroll
            }
        )
        self.vttRegionPrototype = vttRegionInterface.prototype

        let cueListPrototype = context.installHostInterface("TextTrackCueList") { interface in
            interface.getter("length") {
                .number(Double(try Self.requireCueList($0).cues.count))
            }
            interface.method("getCueById", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .null }
                let list = try Self.requireCueList(receiver)
                let id = try context.string(arguments.first ?? .undefined)
                guard !id.isEmpty, let found = list.cues.first(where: { $0.id == id }),
                    let obj = found.object
                else { return .null }
                return .object(obj)
            }
        }
        context.installArrayLikeIterator(on: cueListPrototype)
        self.textTrackCueListPrototype = cueListPrototype

        let trackPrototype = context.installHostInterface(
            "TextTrack",
            inheriting: events.targetPrototype
        ) { interface in
            interface.getter("kind") { .string(try Self.requireTrack($0).kind) }
            interface.getter("label") { .string(try Self.requireTrack($0).label) }
            interface.getter("language") { .string(try Self.requireTrack($0).language) }
            interface.getter("id") { .string(try Self.requireTrack($0).id) }
            interface.getter("inBandMetadataTrackDispatchType") { receiver in
                _ = try Self.requireTrack(receiver)
                return .string("")
            }
            interface.accessor(
                "mode",
                get: { .string(try Self.requireTrack($0).mode) },
                set: { [weak self, weak bridge] receiver, value in
                    guard let self, let bridge else { return }
                    let track = try Self.requireTrack(receiver)
                    try self.setMode(try bridge.context.string(value), of: track, in: bridge)
                }
            )
            interface.getter("cues") { [weak self, weak context] receiver in
                guard let self, let context else { return .null }
                let track = try Self.requireTrack(receiver)
                guard track.mode != "disabled" else { return .null }
                if let existing = track.cueListObject { return .object(existing) }
                let obj = self.makeCueListObject(for: track, activeOnly: false, in: context)
                track.cueListObject = obj
                return .object(obj)
            }
            interface.getter("activeCues") { [weak self, weak context] receiver in
                guard let self, let context else { return .null }
                let track = try Self.requireTrack(receiver)
                guard track.mode != "disabled" else { return .null }
                if let existing = track.activeCueListObject { return .object(existing) }
                let obj = self.makeCueListObject(for: track, activeOnly: true, in: context)
                track.activeCueListObject = obj
                return .object(obj)
            }
            interface.accessor(
                "oncuechange",
                get: { receiver in
                    let track = try Self.requireTrack(receiver)
                    return track.listeners.handler("cuechange", on: track.target)
                },
                set: { receiver, value in
                    let track = try Self.requireTrack(receiver)
                    track.listeners.setHandler("cuechange", on: track.target, to: value)
                }
            )
            interface.method("addCue", length: 1) { [weak self, weak bridge] receiver, arguments in
                guard let self, let bridge else { return .undefined }
                let track = try Self.requireTrack(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("TextTrack.addCue requires a TextTrackCue")
                }
                let cue = try Self.requireCue(first)
                if let obj = cue.object {
                    self.retainedCueObjects[ObjectIdentifier(cue)] = obj
                }
                track.insertCue(cue)
                try self.refreshTrackIfAttached(track, in: bridge)
                return .undefined
            }
            interface.method("removeCue", length: 1) { [weak self, weak bridge] receiver, arguments in
                guard let self, let bridge else { return .undefined }
                let track = try Self.requireTrack(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("TextTrack.removeCue requires a TextTrackCue")
                }
                let cue = try Self.requireCue(first)
                guard track.removeCue(cue) else {
                    throw JSHostException("NotFoundError", "Cue does not belong to this track")
                }
                self.retainedCueObjects.removeValue(forKey: ObjectIdentifier(cue))
                try self.refreshTrackIfAttached(track, in: bridge)
                return .undefined
            }
        }
        self.textTrackPrototype = trackPrototype

        let trackListPrototype = context.installHostInterface(
            "TextTrackList",
            inheriting: events.targetPrototype
        ) { interface in
            interface.getter("length") {
                .number(Double(try Self.requireTrackList($0).tracks.count))
            }
            interface.method("getTrackById", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .null }
                let list = try Self.requireTrackList(receiver)
                let id = try context.string(arguments.first ?? .undefined)
                guard !id.isEmpty, let found = list.tracks.first(where: { $0.id == id }),
                    let obj = found.object
                else { return .null }
                return .object(obj)
            }
            for type in ["change", "addtrack", "removetrack"] {
                interface.accessor(
                    "on" + type,
                    get: { receiver in
                        let list = try Self.requireTrackList(receiver)
                        return list.listeners.handler(type, on: list.target)
                    },
                    set: { receiver, value in
                        let list = try Self.requireTrackList(receiver)
                        list.listeners.setHandler(type, on: list.target, to: value)
                    }
                )
            }
        }
        context.installArrayLikeIterator(on: trackListPrototype)
        self.textTrackListPrototype = trackListPrototype
    }

    func installMediaElementMembers(on prototype: JSHostInterface, in bridge: ScriptBridge) {
        prototype.getter("textTracks") { [weak self, weak bridge] receiver in
            guard let self, let bridge else { return .undefined }
            let node = try bridge.wrappedElement(receiver, as: .webHTMLMediaElement)
            let list = self.trackList(for: node, in: bridge)
            guard let obj = list.object else { return .null }
            return .object(obj)
        }
        prototype.method("addTextTrack", length: 1) { [weak self, weak bridge] receiver, arguments in
            guard let self, let bridge else { return .undefined }
            let node = try bridge.wrappedElement(receiver, as: .webHTMLMediaElement)
            guard let kindArg = arguments.first else {
                throw JSError.type("addTextTrack requires a kind")
            }
            let kind = try bridge.context.string(kindArg)
            guard ScriptTextTrack.validKinds.contains(kind) else {
                throw JSError.type("Invalid TextTrackKind")
            }
            let label: String
            if arguments.count > 1 {
                if case .undefined = arguments[1] {
                    label = ""
                } else {
                    label = try bridge.context.string(arguments[1])
                }
            } else {
                label = ""
            }
            let language: String
            if arguments.count > 2 {
                if case .undefined = arguments[2] {
                    language = ""
                } else {
                    language = try bridge.context.string(arguments[2])
                }
            } else {
                language = ""
            }
            let list = self.trackList(for: node, in: bridge)
            let track = self.makeTrackObject(
                kind: kind,
                label: label,
                language: language,
                id: "",
                mode: "hidden",
                in: bridge
            )
            track.list = list
            list.tracks.append(track)
            if let listObj = list.object, let trackObj = track.object {
                try bridge.events.dispatch(DOMEvent(type: "addtrack"), on: listObj) { eventObj in
                    eventObj["track"] = .object(trackObj)
                }
            }
            return track.object.map(JSValue.object) ?? .null
        }
    }

    func installTrackElement(on prototype: JSHostInterface, in bridge: ScriptBridge) {
        prototype.defineConstants([
            ("NONE", .number(0)), ("LOADING", .number(1)),
            ("LOADED", .number(2)), ("ERROR", .number(3)),
        ])
        prototype.accessor(
            "kind",
            get: { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                let node = try bridge.wrappedElement(receiver, as: .webHTMLTrackElement)
                let raw = node["kind"]?.asciiLowercased ?? "subtitles"
                return .string(ScriptTextTrack.validKinds.contains(raw) ? raw : "metadata")
            },
            set: { [weak bridge] receiver, value in
                guard let bridge else { return }
                let node = try bridge.wrappedElement(receiver, as: .webHTMLTrackElement)
                node.setAttribute("kind", value: try bridge.context.string(value))
                bridge.attributeDidChange("kind", on: node)
            }
        )
        bridge.reflectURL("src", on: prototype, kind: .webHTMLTrackElement)
        bridge.reflectString("srclang", on: prototype, kind: .webHTMLTrackElement)
        bridge.reflectString("label", on: prototype, kind: .webHTMLTrackElement)
        bridge.reflectBoolean("default", on: prototype, kind: .webHTMLTrackElement)
        prototype.getter("readyState") { [weak self, weak bridge] receiver in
            guard let self, let bridge else { return .undefined }
            let node = try bridge.wrappedElement(receiver, as: .webHTMLTrackElement)
            let state = self.ensureTrackElement(node, in: bridge)
            return .number(Double(state.readyState))
        }
        prototype.getter("track") { [weak self, weak bridge] receiver in
            guard let self, let bridge else { return .undefined }
            let node = try bridge.wrappedElement(receiver, as: .webHTMLTrackElement)
            let state = self.ensureTrackElement(node, in: bridge)
            return state.trackState.object.map(JSValue.object) ?? .null
        }
    }

    // MARK: - Track registration & WebVTT loading

    func registerAllTracks(in root: Node, bridge: ScriptBridge) {
        guard !registeredDocuments else { return }
        registeredDocuments = true
        for node in root.descendants where node.namespace == .html && node.tag == "track" {
            if let parent = node.parent,
                parent.namespace == .html && (parent.tag == "video" || parent.tag == "audio")
            {
                trackDidConnect(node, to: parent, in: bridge)
            }
        }
    }

    func trackDidConnect(_ trackNode: Node, to mediaNode: Node, in bridge: ScriptBridge) {
        guard trackNode.namespace == .html, trackNode.tag == "track",
            mediaNode.namespace == .html, mediaNode.tag == "video" || mediaNode.tag == "audio"
        else { return }
        let list = trackList(for: mediaNode, in: bridge)
        let state = ensureTrackElement(trackNode, in: bridge)
        if !list.tracks.contains(where: { $0 === state.trackState }) {
            state.trackState.list = list
            list.tracks.append(state.trackState)
        }
        if trackNode["default"] != nil && state.trackState.mode == "disabled" {
            let hasOtherDefaultShowing = list.tracks.contains {
                $0 !== state.trackState && $0.mode == "showing"
            }
            if !hasOtherDefaultShowing {
                state.trackState.mode = "showing"
            }
        }
        loadTrackIfNeeded(state, in: bridge)
    }

    func trackDidDisconnect(_ trackNode: Node, from mediaNode: Node) {
        guard let list = trackLists[ObjectIdentifier(mediaNode)],
            let state = trackElements[ObjectIdentifier(trackNode)]
        else { return }
        list.tracks.removeAll { $0 === state.trackState }
        if state.trackState.list === list { state.trackState.list = nil }
        state.loadTask?.cancel()
        state.loadTask = nil
    }

    func attributeDidChange(_ name: String, on node: Node, in bridge: ScriptBridge) {
        guard node.namespace == .html, node.tag == "track" else { return }
        let state = ensureTrackElement(node, in: bridge)
        switch name {
        case "src":
            loadTrackIfNeeded(state, in: bridge)
        case "default":
            if node["default"] != nil && state.trackState.mode == "disabled" {
                state.trackState.mode = "showing"
                loadTrackIfNeeded(state, in: bridge)
            }
        default:
            break
        }
    }

    func deliver(in bridge: ScriptBridge, session: BrowserSession) throws {
        while let message = inbox.take(before: nil)?.message {
            guard let state = trackElements[message.id], state.generation == message.generation else {
                continue
            }
            guard let node = state.node else { continue }
            switch message.event {
            case .start(let src):
                let policy = bridge.policy.textTrackPolicy
                let resources = Resources(
                    base: bridge.location.url,
                    session: session,
                    network: bridge.policy.network
                )
                let generation = message.generation
                let id = message.id
                let now = bridge.timers.now
                state.loadTask = Task { [inbox] in
                    do {
                        let text = try await resources.textTrack(src, policy: policy)
                        guard !Task.isCancelled else { return }
                        inbox.post((id, generation, .loaded(text)), at: now())
                    } catch {
                        guard !Task.isCancelled else { return }
                        inbox.post((id, generation, .failed), at: now())
                    }
                }
            case .loaded(let sourceText):
                state.loadTask = nil
                state.readyState = 2
                let parsed = WebVTTParser.parseDocument(sourceText)
                for oldCue in state.trackState.cues {
                    retainedCueObjects.removeValue(forKey: ObjectIdentifier(oldCue))
                }
                state.trackState.cues.removeAll()
                state.trackState.activeCueStates.removeAll()
                let regionObjects = parsed.regions.map { makeVTTRegionObject($0, in: bridge) }
                for item in parsed.cues {
                    let regionObject = item.regionIndex.flatMap {
                        regionObjects.indices.contains($0) ? regionObjects[$0] : nil
                    }
                    let cue = makeVTTCueObject(item, regionObject: regionObject, in: bridge)
                    state.trackState.insertCue(cue)
                }
                if state.trackState.mode != "disabled" {
                    try refreshTrackIfAttached(state.trackState, in: bridge)
                }
                try node.dispatchEvent(DOMEvent(type: "load"))
                bridge.needsPaint = true
            case .failed:
                state.loadTask = nil
                state.readyState = 3
                try node.dispatchEvent(DOMEvent(type: "error"))
            }
        }
    }

    func updateActiveCues(for mediaNode: Node, currentTime: Double, in bridge: ScriptBridge) throws {
        guard let list = trackLists[ObjectIdentifier(mediaNode)] else { return }
        var captionChanged = false
        for track in list.tracks where track.mode != "disabled" {
            let changed = try updateTrackCues(track, currentTime: currentTime, in: bridge)
            if changed && track.isShowingCaptions { captionChanged = true }
        }
        if captionChanged { bridge.needsPaint = true }
    }

    /// Changes a track's mode as the script setter does, for script and for native controls.
    func setMode(_ next: String, of track: ScriptTextTrack, in bridge: ScriptBridge) throws {
        guard ScriptTextTrack.validModes.contains(next), track.mode != next else { return }
        track.mode = next
        if next == "disabled" {
            for cue in track.activeCueStates { cue.isActive = false }
            track.activeCueStates.removeAll()
        } else {
            try refreshTrackIfAttached(track, in: bridge)
        }
        if let listObj = track.list?.object {
            try bridge.events.dispatch(DOMEvent(type: "change"), on: listObj)
        }
        bridge.needsPaint = true
    }

    /// Whether a media element has subtitle or caption tracks, and whether one is showing.
    func captionTracks(for mediaNode: Node) -> (available: Bool, showing: Bool) {
        let tracks = trackLists[ObjectIdentifier(mediaNode)]?.tracks.filter(\.carriesCaptions) ?? []
        return (!tracks.isEmpty, tracks.contains(where: \.isShowingCaptions))
    }

    /// The native captions button: hides the showing tracks, or shows the first one.
    func toggleCaptions(for mediaNode: Node, in bridge: ScriptBridge) throws {
        let tracks = trackLists[ObjectIdentifier(mediaNode)]?.tracks.filter(\.carriesCaptions) ?? []
        let showing = tracks.filter(\.isShowingCaptions)
        if showing.isEmpty {
            if let first = tracks.first { try setMode("showing", of: first, in: bridge) }
        } else {
            for track in showing { try setMode("disabled", of: track, in: bridge) }
        }
    }

    func activeCaptionLines(for mediaNode: Node) -> [String] {
        guard let list = trackLists[ObjectIdentifier(mediaNode)] else { return [] }
        var lines: [String] = []
        for track in list.tracks where track.isShowingCaptions {
            for cue in track.activeCueStates where !cue.text.isEmpty {
                lines.append(cue.text)
            }
        }
        return lines
    }

    func close() {
        for state in trackElements.values {
            state.loadTask?.cancel()
            state.trackState.releaseReferences()
        }
        for list in trackLists.values {
            for track in list.tracks { track.releaseReferences() }
            list.releaseReferences()
        }
        trackElements.removeAll()
        trackLists.removeAll()
        retainedTrackObjects.removeAll()
        retainedCueObjects.removeAll()
        retainedListObjects.removeAll()
        inbox = DocumentInbox()
    }

    // MARK: - Helpers

    private func trackList(for mediaNode: Node, in bridge: ScriptBridge) -> ScriptTextTrackList {
        install(in: bridge)
        let key = ObjectIdentifier(mediaNode)
        if let existing = trackLists[key] { return existing }
        let list = ScriptTextTrackList(mediaNode: mediaNode, events: bridge.events)
        if let prototype = textTrackListPrototype {
            let object = bridge.context.makeHostObject(prototype: prototype)
            object.hostState = list
            object.defineLiveProperties(
                indexed: true,
                keys: { [weak list] in (list?.tracks ?? []).indices.map(String.init) },
                value: { [weak list] key in
                    guard let index = Int(key), index >= 0, String(index) == key,
                        let tracks = list?.tracks, tracks.indices.contains(index),
                        let obj = tracks[index].object
                    else { return nil }
                    return .object(obj)
                }
            )
            list.object = object
            retainedListObjects[ObjectIdentifier(list)] = object
        }
        trackLists[key] = list
        for child in mediaNode.children where child.namespace == .html && child.tag == "track" {
            trackDidConnect(child, to: mediaNode, in: bridge)
        }
        return list
    }

    private func ensureTrackElement(_ node: Node, in bridge: ScriptBridge) -> TrackElementState {
        install(in: bridge)
        let key = ObjectIdentifier(node)
        if let existing = trackElements[key] { return existing }
        let rawKind = node["kind"]?.asciiLowercased ?? "subtitles"
        let kind = ScriptTextTrack.validKinds.contains(rawKind) ? rawKind : "metadata"
        let mode = node["default"] != nil ? "showing" : "disabled"
        let track = makeTrackObject(
            kind: kind,
            label: node["label"] ?? "",
            language: node["srclang"] ?? "",
            id: node["id"] ?? "",
            mode: mode,
            in: bridge
        )
        let state = TrackElementState(node: node, trackState: track)
        trackElements[key] = state
        return state
    }

    private func makeTrackObject(
        kind: String,
        label: String,
        language: String,
        id: String,
        mode: String,
        in bridge: ScriptBridge
    ) -> ScriptTextTrack {
        let state = ScriptTextTrack(
            kind: kind,
            label: label,
            language: language,
            id: id,
            mode: mode,
            events: bridge.events
        )
        if let prototype = textTrackPrototype {
            let object = bridge.context.makeHostObject(prototype: prototype)
            object.hostState = state
            state.object = object
            retainedTrackObjects[ObjectIdentifier(state)] = object
        }
        return state
    }

    private func makeCueListObject(
        for track: ScriptTextTrack,
        activeOnly: Bool,
        in context: JSContext
    ) -> JSObject {
        let list = ScriptTextTrackCueList(track: track, activeOnly: activeOnly)
        let object = context.makeHostObject(prototype: textTrackCueListPrototype!)
        object.hostState = list
        object.defineLiveProperties(
            indexed: true,
            keys: { [weak list] in (list?.cues ?? []).indices.map(String.init) },
            value: { [weak list] key in
                guard let index = Int(key), index >= 0, String(index) == key,
                    let cues = list?.cues, cues.indices.contains(index),
                    let obj = cues[index].object
                else { return nil }
                return .object(obj)
            }
        )
        return object
    }

    private func makeVTTRegionObject(_ parsed: ParsedVTTRegion, in bridge: ScriptBridge) -> JSObject? {
        guard let prototype = vttRegionPrototype else { return nil }
        let region = ScriptVTTRegion(parsed: parsed)
        let object = bridge.context.makeHostObject(prototype: prototype)
        object.hostState = region
        region.object = object
        return object
    }

    private func makeVTTCueObject(
        _ parsed: ParsedVTTCue,
        regionObject: JSObject?,
        in bridge: ScriptBridge
    ) -> ScriptTextTrackCue {
        let cue = ScriptTextTrackCue(
            startTime: parsed.startTime,
            endTime: parsed.endTime,
            text: parsed.text,
            events: bridge.events
        )
        cue.id = parsed.id
        cue.regionObject = regionObject
        cue.vertical = parsed.vertical
        cue.snapToLines = parsed.snapToLines
        cue.line = parsed.line
        cue.lineAlign = parsed.lineAlign
        cue.position = parsed.position
        cue.positionAlign = parsed.positionAlign
        cue.size = parsed.size
        cue.align = parsed.align
        if let prototype = vttCuePrototype {
            let object = bridge.context.makeHostObject(prototype: prototype)
            object.hostState = cue
            cue.object = object
            retainedCueObjects[ObjectIdentifier(cue)] = object
        }
        return cue
    }

    private func loadTrackIfNeeded(_ state: TrackElementState, in bridge: ScriptBridge) {
        guard let node = state.node, let src = node["src"], !src.isEmpty else { return }
        guard state.loadedSource != src else { return }
        state.loadTask?.cancel()
        state.loadTask = nil
        state.loadedSource = src
        state.readyState = 1
        state.generation &+= 1
        inbox.post((ObjectIdentifier(node), state.generation, .start(src)), at: bridge.timers.now())
    }

    private func refreshTrackIfAttached(_ track: ScriptTextTrack, in bridge: ScriptBridge) throws {
        guard track.mode != "disabled" else { return }
        let currentTime: Double
        if let mediaNode = track.list?.mediaNode, mediaNode.htmlInterface == .webHTMLVideoElement {
            let element = bridge.video.element(for: mediaNode)
            currentTime = bridge.mediaPresentation.currentTime(for: mediaNode) ?? element.currentTime
        } else {
            currentTime = 0
        }
        let changed = try updateTrackCues(track, currentTime: currentTime, in: bridge)
        if changed && track.isShowingCaptions { bridge.needsPaint = true }
    }

    @discardableResult
    private func updateTrackCues(
        _ track: ScriptTextTrack,
        currentTime: Double,
        in bridge: ScriptBridge
    ) throws -> Bool {
        let nextActive = track.cues.filter { $0.matches(time: currentTime) }
        let oldIDs = track.activeCueStates.map(ObjectIdentifier.init)
        let newIDs = nextActive.map(ObjectIdentifier.init)
        guard oldIDs != newIDs else { return false }

        let exiting = track.activeCueStates.filter { cue in
            !nextActive.contains(where: { $0 === cue })
        }
        let entering = nextActive.filter { cue in
            !track.activeCueStates.contains(where: { $0 === cue })
        }
        for cue in exiting { cue.isActive = false }
        for cue in entering { cue.isActive = true }
        track.activeCueStates = nextActive

        for cue in exiting {
            if let cueObj = cue.object {
                try bridge.events.dispatch(DOMEvent(type: "exit"), on: cueObj)
            }
        }
        for cue in entering {
            if let cueObj = cue.object {
                try bridge.events.dispatch(DOMEvent(type: "enter"), on: cueObj)
            }
        }
        if let trackObj = track.object {
            try bridge.events.dispatch(DOMEvent(type: "cuechange"), on: trackObj)
        }
        return true
    }

    private static func validateRegionPercentage(
        _ value: JSValue,
        name: String,
        in context: JSContext
    ) throws -> Double {
        let number = try context.number(value)
        guard number.isFinite else {
            throw JSError.type("VTTRegion \(name) must be finite")
        }
        guard (0...100).contains(number) else {
            throw JSHostException("IndexSizeError", "VTTRegion \(name) must be between 0 and 100")
        }
        return number
    }

    private static func requireRegion(_ value: JSValue) throws -> ScriptVTTRegion {
        guard case .object(let object) = value,
            let state = object.hostState as? ScriptVTTRegion
        else { throw JSError.type("Expected a VTTRegion") }
        return state
    }

    private static func requireCue(_ value: JSValue) throws -> ScriptTextTrackCue {
        guard case .object(let object) = value,
            let state = object.hostState as? ScriptTextTrackCue
        else { throw JSError.type("Expected a TextTrackCue") }
        return state
    }

    private static func requireCueList(_ value: JSValue) throws -> ScriptTextTrackCueList {
        guard case .object(let object) = value,
            let state = object.hostState as? ScriptTextTrackCueList
        else { throw JSError.type("Expected a TextTrackCueList") }
        return state
    }

    private static func requireTrack(_ value: JSValue) throws -> ScriptTextTrack {
        guard case .object(let object) = value,
            let state = object.hostState as? ScriptTextTrack
        else { throw JSError.type("Expected a TextTrack") }
        return state
    }

    private static func requireTrackList(_ value: JSValue) throws -> ScriptTextTrackList {
        guard case .object(let object) = value,
            let state = object.hostState as? ScriptTextTrackList
        else { throw JSError.type("Expected a TextTrackList") }
        return state
    }
}
