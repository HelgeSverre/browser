import CSS
import DOM
import Foundation
import JavaScript
import Layout
import Networking

/// CSS Font Loading §4.1 `FontFace` host state.
final class ScriptFontFace: JSReferenceHolder {
    enum Status: String {
        case unloaded
        case loading
        case loaded
        case error
    }

    var family: String
    var style: String = "normal"
    var weight: String = "normal"
    var stretch: String = "normal"
    var unicodeRange: String = "U+0-10FFFF"
    var variant: String = "normal"
    var featureSettings: String = "normal"
    var variationSettings: String = "normal"
    var display: String = "auto"

    /// The descriptors that replace or scale metrics of the font, with their initial values.
    static let metricDescriptors = [
        (member: "ascentOverride", descriptor: "ascent-override", initial: "normal"),
        (member: "descentOverride", descriptor: "descent-override", initial: "normal"),
        (member: "lineGapOverride", descriptor: "line-gap-override", initial: "normal"),
        (member: "sizeAdjust", descriptor: "size-adjust", initial: "100%"),
    ]
    /// The values that differ from the initial ones, by descriptor.
    private var metrics: [String: String] = [:]

    func metric(_ descriptor: String) -> String? { metrics[descriptor] }

    /// Returns the text of a descriptor as the script gave it.
    static func checked(_ value: String, as descriptor: String) throws -> String {
        guard FontFaceRule.descriptor(value, named: descriptor) != nil else {
            throw JSHostException("SyntaxError", "Invalid \(descriptor) descriptor")
        }
        return value
    }

    func setMetric(_ descriptor: String, to value: String) throws {
        guard let value = FontFaceRule.descriptor(value, named: descriptor) else {
            throw JSHostException("SyntaxError", "Invalid \(descriptor) descriptor")
        }
        metrics[descriptor] = value
    }

    /// Takes the metrics of an `@font-face` rule.
    func setMetrics(from rule: FontFaceRule) {
        func text(_ percentage: Double?) -> String? {
            percentage.map { JSValue.number($0).description + "%" }
        }
        metrics["ascent-override"] = text(rule.metrics.ascent)
        metrics["descent-override"] = text(rule.metrics.descent)
        metrics["line-gap-override"] = text(rule.metrics.lineGap)
        metrics["size-adjust"] = text(rule.sizeAdjust)
    }

    private(set) var status: Status = .unloaded
    let sources: [FontFaceSource]
    /// The font that a script passed instead of sources.
    private let binaryData: Data?
    /// The decoded font, once it has loaded.
    private var file: FontFile?
    /// Whether the face stands for an `@font-face` rule, which layout reads from its style sheet.
    let isCSSConnected: Bool
    var loadedPromise: JSHostPromise?
    weak var object: JSObject?
    private var waitingSets: [WeakSetBox] = []
    private var completionWaiters: [(Result<ScriptFontFace, any Error>) throws -> Void] = []
    private var settledError: (any Error)?
    private var activeFetchID: Int?
    private var cachedParsedUnicodeRange: RangeSet<UInt32>?
    private var unicodeRangeCachedFor: String?

    private final class WeakSetBox {
        weak var set: ScriptFontFaceSet?
        init(_ set: ScriptFontFaceSet) { self.set = set }
    }

    init(
        family: String,
        sources: [FontFaceSource],
        binaryData: Data? = nil,
        isCSSConnected: Bool = false
    ) {
        self.isCSSConnected = isCSSConnected
        self.family = family
        self.sources = sources
        self.binaryData = binaryData
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(loadedPromise)
    }

    /// The face for layout, or nil while it cannot be used.
    var source: FontSource? {
        guard !isCSSConnected, let file else { return nil }
        // An omitted range does not constrain the axes of a variable font.
        let ranges = [("font-weight", weight), ("font-width", stretch)].filter { $0.1 != "normal" }
        let descriptors =
            ranges
            + [
                ("font-style", style), ("unicode-range", unicodeRange),
                ("font-feature-settings", featureSettings),
                ("font-variation-settings", variationSettings),
            ]
            + metrics.map { ($0.key, $0.value) }
        let rule = FontFaceRule(
            family: normalizedFamily,
            descriptors: descriptors.map { (name: $0.0, value: $0.1) }
        )
        return FontSource(rule: rule, file: file)
    }

    /// Scripts can change the descriptors of a face that is in use.
    func descriptorsDidChange() {
        guard source != nil else { return }
        for box in waitingSets { box.set?.sourcesDidChange() }
    }

    func registerObserver(_ set: ScriptFontFaceSet) {
        waitingSets.removeAll { $0.set == nil }
        if !waitingSets.contains(where: { $0.set === set }) {
            waitingSets.append(WeakSetBox(set))
        }
    }

    func unregisterObserver(_ set: ScriptFontFaceSet) {
        waitingSets.removeAll { $0.set == nil || $0.set === set }
    }

    var normalizedFamily: String {
        Self.normalizeFamily(family)
    }

    var parsedUnicodeRange: RangeSet<UInt32>? {
        if unicodeRangeCachedFor == unicodeRange { return cachedParsedUnicodeRange }
        unicodeRangeCachedFor = unicodeRange
        cachedParsedUnicodeRange = Self.parseUnicodeRangeSet(unicodeRange)
        return cachedParsedUnicodeRange
    }

    func matches(spec: ParsedFontSpec, text: String?) -> Bool {
        guard spec.families.contains(where: { Self.normalizeFamily($0) == normalizedFamily }) else {
            return false
        }
        let faceItalic = style.asciiLowercased.contains("italic") || style.asciiLowercased.contains("oblique")
        let specItalic = spec.style == "italic" || spec.style == "oblique"
        if faceItalic != specItalic {
            // Allow matching when family matches and only one face exists for a family in fontSpec fallback.
            // Still check weight strictly if explicitly specified below.
            if spec.hasExplicitStyle { return false }
        }
        if let range = Self.parseWeightRange(weight), let desired = spec.weight {
            if !range.contains(desired) && spec.hasExplicitWeight { return false }
        }
        if let text, !text.isEmpty, let allowed = parsedUnicodeRange {
            let coversAny = text.unicodeScalars.contains { allowed.contains($0.value) }
            if !coversAny { return false }
        }
        return true
    }

    func whenSettled(
        in context: JSContext,
        _ waiter: @escaping (Result<ScriptFontFace, any Error>) throws -> Void
    ) throws {
        switch status {
        case .loaded:
            try waiter(.success(self))
        case .error:
            try waiter(
                .failure(settledError ?? JSHostException("SyntaxError", "Failed to load font face"))
            )
        case .unloaded, .loading:
            completionWaiters.append(waiter)
        }
    }

    @discardableResult
    func startLoad(in bridge: ScriptBridge) throws -> JSValue {
        let context = bridge.context
        let promise: JSHostPromise
        if let existing = loadedPromise {
            promise = existing
        } else {
            let created = try context.makePromise(handled: true)
            loadedPromise = created
            promise = created
        }

        if status == .loaded || status == .error || status == .loading {
            return promise.value
        }

        status = .loading
        notifyLoadingStarted(in: bridge)

        if let binaryData {
            let file = FontFile(binaryData)
            guard file.isValid else {
                try finishFailure(Self.decodingError, in: bridge)
                return promise.value
            }
            try finish(with: file, in: bridge)
        } else {
            try loadSource(
                at: 0,
                after: JSHostException("SyntaxError", "Invalid font source"),
                in: bridge
            )
        }
        return promise.value
    }

    private static let decodingError = JSHostException("SyntaxError", "Failed to decode font data")

    /// Loads the first usable source from an index on. The error tells why the source before it failed.
    private func loadSource(at index: Int, after error: JSHostException, in bridge: ScriptBridge) throws {
        guard sources.indices.contains(index) else { return try finishFailure(error, in: bridge) }
        let sourceURL: String
        switch sources[index] {
        case .local(let name):
            if let file = FontFile(localName: name) { return try finish(with: file, in: bridge) }
            let error = JSHostException("NetworkError", "No installed font has this name")
            return try loadSource(at: index + 1, after: error, in: bridge)
        case .url(let url): sourceURL = url
        }

        if sourceURL.lowercased().hasPrefix("data:") {
            guard let data = Self.decodeDataURL(sourceURL) else {
                let error = JSHostException("SyntaxError", "Invalid font data URL")
                return try loadSource(at: index + 1, after: error, in: bridge)
            }
            return try use(data, ofSourceAt: index, in: bridge)
        }

        let base = bridge.documentBaseURL.flatMap { URL(string: $0.href) } ?? bridge.location.documentURL
        guard let resolved = URL(string: sourceURL, relativeTo: base)?.absoluteURL else {
            let error = JSHostException("SyntaxError", "Invalid font URL")
            return try loadSource(at: index + 1, after: error, in: bridge)
        }

        let referrer = RequestReferrer(
            bridge.location.documentURL,
            policy: bridge.policy.referrerPolicy
        )
        var buffer = Data()
        var statusCode = 0
        let id = bridge.fetches.enqueue(
            .stream { [weak self, weak bridge] update in
                guard let self, let bridge else { return }
                switch update {
                case .sent: break
                case .headers(let head):
                    statusCode = head.status
                case .bytes(let chunk):
                    buffer.append(chunk)
                case .complete:
                    self.activeFetchID = nil
                    guard (200...299).contains(statusCode) else {
                        let error = JSHostException(
                            "NetworkError",
                            "Font request failed with HTTP \(statusCode)"
                        )
                        return try self.loadSource(at: index + 1, after: error, in: bridge)
                    }
                    try self.use(buffer, ofSourceAt: index, in: bridge)
                case .failure, .policyFailure, .timeout:
                    self.activeFetchID = nil
                    let error = JSHostException("NetworkError", "Failed to load font resource")
                    try self.loadSource(at: index + 1, after: error, in: bridge)
                }
            },
            url: resolved,
            client: bridge.location.documentURL,
            referrer: referrer,
            method: .get,
            credentials: .sameOrigin,
            policy: bridge.policy,
            context: bridge.context
        )
        activeFetchID = id
    }

    private func notifyLoadingStarted(in bridge: ScriptBridge) {
        waitingSets.removeAll { $0.set == nil }
        for box in waitingSets {
            try? box.set?.faceDidStartLoading(self, in: bridge)
        }
    }

    private func use(_ data: Data, ofSourceAt index: Int, in bridge: ScriptBridge) throws {
        let file = FontFile(data)
        guard file.isValid else {
            return try loadSource(at: index + 1, after: Self.decodingError, in: bridge)
        }
        try finish(with: file, in: bridge)
    }

    private func finish(with file: FontFile, in bridge: ScriptBridge) throws {
        self.file = file
        try finishSuccess(in: bridge)
    }

    private func finishSuccess(in bridge: ScriptBridge) throws {
        status = .loaded
        settledError = nil
        if let loadedPromise, let object {
            try bridge.context.resolve(loadedPromise, with: .object(object))
        }
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for waiter in waiters { try waiter(.success(self)) }
        waitingSets.removeAll { $0.set == nil }
        for box in waitingSets {
            try box.set?.faceDidFinishLoading(self, succeeded: true, in: bridge)
        }
    }

    private func finishFailure(_ error: any Error, in bridge: ScriptBridge) throws {
        status = .error
        settledError = error
        if let loadedPromise {
            try bridge.context.reject(loadedPromise, because: error)
        }
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for waiter in waiters { try waiter(.failure(error)) }
        waitingSets.removeAll { $0.set == nil }
        for box in waitingSets {
            try box.set?.faceDidFinishLoading(self, succeeded: false, in: bridge)
        }
    }

    static func decodeDataURL(_ raw: String) -> Data? {
        guard let comma = raw.firstIndex(of: ",") else { return nil }
        let header = raw[raw.index(raw.startIndex, offsetBy: 5)..<comma].lowercased()
        let payload = String(raw[raw.index(after: comma)...])
        if header.contains(";base64") {
            let cleaned = payload.filter { !$0.isWhitespace }
            return Data(base64Encoded: cleaned)
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }

    static func normalizeFamily(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2,
            (value.first == "\"" && value.last == "\"") || (value.first == "'" && value.last == "'")
        {
            value.removeFirst()
            value.removeLast()
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func parseAbsoluteWeight(_ raw: String) -> Double? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "normal": return 400
        case "bold": return 700
        default:
            guard let value = Double(lower), value >= 1, value <= 1000 else { return nil }
            return value
        }
    }

    static func parseWeightRange(_ raw: String) -> ClosedRange<Double>? {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...2).contains(tokens.count) else { return nil }
        let values = tokens.compactMap(parseAbsoluteWeight)
        guard values.count == tokens.count, let low = values.min(), let high = values.max() else {
            return nil
        }
        return low...high
    }

    static func parseUnicodeRangeSet(_ raw: String) -> RangeSet<UInt32>? {
        guard let normalized = FontFaceRule.serializedUnicodeRange(raw) else { return nil }
        var ranges: [Range<UInt32>] = []
        for part in normalized.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("U+") else { return nil }
            let body = trimmed.dropFirst(2)
            let endpoints = body.split(separator: "-", omittingEmptySubsequences: false)
            if endpoints.count == 1, let value = UInt32(endpoints[0], radix: 16), value <= 0x10_FFFF {
                ranges.append(value..<(value + 1))
            } else if endpoints.count == 2,
                let lower = UInt32(endpoints[0], radix: 16),
                let upper = UInt32(endpoints[1], radix: 16),
                lower <= upper, upper <= 0x10_FFFF
            {
                ranges.append(lower..<(upper + 1))
            } else {
                return nil
            }
        }
        return RangeSet(ranges)
    }
}

struct ParsedFontSpec {
    let families: [String]
    let style: String
    let weight: Double?
    let hasExplicitStyle: Bool
    let hasExplicitWeight: Bool

    static func parse(_ input: String) -> ParsedFontSpec? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Split shorthand tokens outside quotes until the font-size token is found.
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var index = trimmed.startIndex
        var familyStart: String.Index?

        let sizeKeywords: Set<String> = [
            "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large",
            "smaller", "larger",
        ]

        func isFontSize(_ token: String) -> Bool {
            let lower = token.lowercased()
            let base = lower.split(separator: "/", maxSplits: 1).first.map(String.init) ?? lower
            if sizeKeywords.contains(base) { return true }
            guard let first = base.first, first.isNumber || first == "." || first == "+" else {
                return false
            }
            var sawDigit = false
            var split = base.startIndex
            while split < base.endIndex {
                let ch = base[split]
                if ch.isNumber {
                    sawDigit = true
                    split = base.index(after: split)
                } else if ch == "." || ch == "+" || ch == "-" {
                    split = base.index(after: split)
                } else {
                    break
                }
            }
            guard sawDigit else { return false }
            let unit = String(base[split...])
            return !unit.isEmpty
        }

        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                index = trimmed.index(after: index)
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
                index = trimmed.index(after: index)
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    if tokens.last == "oblique", CSSFontStyle("oblique " + current) != nil {
                        // The angle belongs to the style.
                    } else if isFontSize(current) {
                        var after = index
                        while after < trimmed.endIndex && trimmed[after].isWhitespace {
                            after = trimmed.index(after: after)
                        }
                        if after < trimmed.endIndex && trimmed[after] == "/" {
                            after = trimmed.index(after: after)
                            while after < trimmed.endIndex && trimmed[after].isWhitespace {
                                after = trimmed.index(after: after)
                            }
                            while after < trimmed.endIndex && !trimmed[after].isWhitespace {
                                after = trimmed.index(after: after)
                            }
                            while after < trimmed.endIndex && trimmed[after].isWhitespace {
                                after = trimmed.index(after: after)
                            }
                        }
                        familyStart = after
                        break
                    } else {
                        tokens.append(current.lowercased())
                    }
                    current = ""
                }
                index = trimmed.index(after: index)
                continue
            }
            current.append(ch)
            index = trimmed.index(after: index)
        }

        guard let start = familyStart else { return nil }
        let familyText = trimmed[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        let families = cssFontFamilies(familyText)
        guard !families.isEmpty else { return nil }

        var style = "normal"
        var weight: Double? = CSSFontWeight.normal
        var hasExplicitStyle = false
        var hasExplicitWeight = false

        let stretchKeywords: Set<String> = [
            "ultra-condensed", "extra-condensed", "condensed", "semi-condensed",
            "semi-expanded", "expanded", "extra-expanded", "ultra-expanded",
        ]
        for token in tokens {
            if token == "italic" || token == "oblique" {
                style = token
                hasExplicitStyle = true
            } else if token == "normal" {
                continue
            } else if let parsedWeight = ScriptFontFace.parseAbsoluteWeight(token) {
                weight = parsedWeight
                hasExplicitWeight = true
            } else if token == "bolder" {
                weight = 700
                hasExplicitWeight = true
            } else if token == "lighter" {
                weight = 300
                hasExplicitWeight = true
            } else if stretchKeywords.contains(token) || token.hasSuffix("%") {
                continue
            } else if token == "small-caps" {
                continue
            } else {
                return nil
            }
        }

        return ParsedFontSpec(
            families: families,
            style: style,
            weight: weight,
            hasExplicitStyle: hasExplicitStyle,
            hasExplicitWeight: hasExplicitWeight
        )
    }
}

/// CSS Font Loading §4.3 `FontFaceSet` (`document.fonts`).
final class ScriptFontFaceSet: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private weak var bridge: ScriptBridge?
    weak var object: JSObject?
    // The set owns the wrappers that script can retrieve. Each wrapper
    // owns its face state, which points back to the wrapper weakly.
    private var members: [JSObject] = []
    private var faces: some Sequence<ScriptFontFace> {
        members.lazy.compactMap { $0.hostState as? ScriptFontFace }
    }
    /// The loaded faces that scripts added, for layout.
    var sources: [FontSource] { faces.compactMap(\.source) }
    /// Reading document.fonts can create the set without adding any faces
    /// beyond the ones already tracked by the style sheet and font loader.
    var hasScriptFaces: Bool { faces.contains { !$0.isCSSConnected } }
    private var readyPromise: JSHostPromise?
    private var readyIsPending = false
    private var loadingBatch: [ScriptFontFace] = []
    private var finishedInBatch: [ScriptFontFace] = []
    private var failedInBatch: [ScriptFontFace] = []
    private var lastSyncedRevision: UInt64?

    init(bridge: ScriptBridge, listeners: ScriptEventListeners) {
        self.bridge = bridge
        self.listeners = listeners
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(readyPromise)
        members.claimStorage()
        for object in members { graph.visit(.object(object)) }
    }

    var status: String {
        syncStyleSheetFaces()
        return faces.contains { $0.status == .loading } ? "loading" : "loaded"
    }

    var size: Int {
        syncStyleSheetFaces()
        return members.count
    }

    func ready(in context: JSContext) throws -> JSValue {
        if let readyPromise { return readyPromise.value }
        let promise = try context.makePromise(handled: true)
        readyPromise = promise
        if faces.contains(where: { $0.status == .loading }) {
            readyIsPending = true
        } else if let object {
            readyIsPending = false
            try context.resolve(promise, with: .object(object))
        }
        return promise.value
    }

    /// The fonts for layout are different ones, or have other descriptors.
    func sourcesDidChange() {
        guard let bridge, bridge.documentFontFaces === self else { return }
        bridge.needsLayout = true
    }

    func add(_ face: ScriptFontFace) {
        guard let object = face.object, !has(face) else { return }
        members.append(object)
        face.registerObserver(self)
        if face.source != nil { sourcesDidChange() }
        if face.status == .loading, !readyIsPending, let context = bridge?.context {
            readyPromise = try? context.makePromise(handled: true)
            readyIsPending = true
        }
    }

    func delete(_ face: ScriptFontFace) -> Bool {
        guard let index = members.firstIndex(where: { $0 === face.object }) else { return false }
        members.remove(at: index)
        face.unregisterObserver(self)
        if face.source != nil { sourcesDidChange() }
        checkBatchCompletion()
        return true
    }

    func clear() {
        syncStyleSheetFaces()
        for face in faces { face.unregisterObserver(self) }
        let changesLayout = !sources.isEmpty
        members.removeAll()
        if changesLayout { sourcesDidChange() }
        loadingBatch.removeAll()
        finishedInBatch.removeAll()
        failedInBatch.removeAll()
        if readyIsPending, let readyPromise, let object, let context = bridge?.context {
            readyIsPending = false
            try? context.resolve(readyPromise, with: .object(object))
        }
    }

    func has(_ face: ScriptFontFace) -> Bool {
        members.contains { $0 === face.object }
    }

    func snapshotFaces() -> [JSObject] {
        syncStyleSheetFaces()
        return members
    }

    func matching(spec: ParsedFontSpec, text: String?) -> [ScriptFontFace] {
        syncStyleSheetFaces()
        return faces.filter { $0.matches(spec: spec, text: text) }
    }

    func faceDidStartLoading(_ face: ScriptFontFace, in bridge: ScriptBridge) throws {
        let wasEmpty = loadingBatch.isEmpty
        if !loadingBatch.contains(where: { $0 === face }) {
            loadingBatch.append(face)
        }
        if !readyIsPending {
            readyPromise = try bridge.context.makePromise(handled: true)
            readyIsPending = true
        }
        if wasEmpty {
            dispatchLoadEvent("loading", faces: [face], in: bridge)
        }
    }

    func faceDidFinishLoading(_ face: ScriptFontFace, succeeded: Bool, in bridge: ScriptBridge) throws {
        if succeeded {
            finishedInBatch.append(face)
            if face.source != nil { sourcesDidChange() }
        } else {
            failedInBatch.append(face)
        }
        checkBatchCompletion()
    }

    private func checkBatchCompletion() {
        guard let bridge else { return }
        guard !faces.contains(where: { $0.status == .loading }) else { return }
        let done = finishedInBatch
        let failed = failedInBatch
        loadingBatch.removeAll()
        finishedInBatch.removeAll()
        failedInBatch.removeAll()
        if !done.isEmpty {
            dispatchLoadEvent("loadingdone", faces: done, in: bridge)
        }
        if !failed.isEmpty {
            dispatchLoadEvent("loadingerror", faces: failed, in: bridge)
        }
        if readyIsPending, let readyPromise, let object {
            readyIsPending = false
            try? bridge.context.resolve(readyPromise, with: .object(object))
        }
    }

    private func dispatchLoadEvent(_ type: String, faces: [ScriptFontFace], in bridge: ScriptBridge) {
        guard let object else { return }
        let event = DOMEvent(type: type, bubbles: false, cancelable: false)
        let values = faces.compactMap { $0.object.map(JSValue.object) }
        try? bridge.dispatchFontFaceSetLoadEvent(event, on: object, fontFaces: values)
    }

    private func syncStyleSheetFaces() {
        guard let bridge else { return }
        let revision = bridge.authorSheets.revision
        if lastSyncedRevision == revision { return }
        lastSyncedRevision = revision
        let text = bridge.authorSheets.snapshot(for: bridge.document).text
        guard !text.isEmpty else { return }
        let sheet = StyleSheet(text, viewportWidth: bridge.viewportWidth)
        for rule in sheet.fontFaces {
            let normalizedFamily = ScriptFontFace.normalizeFamily(rule.family)
            let alreadyTracked = faces.contains {
                $0.normalizedFamily == normalizedFamily && $0.sources == rule.sources
            }
            if alreadyTracked { continue }
            let state = ScriptFontFace(
                family: rule.family,
                sources: rule.sources,
                isCSSConnected: true
            )
            state.setMetrics(from: rule)
            state.style = rule.style.text
            state.featureSettings = CSSFontSetting.serialize(rule.features, as: .feature)
            state.variationSettings = CSSFontSetting.serialize(rule.variations, as: .variation)
            if let weight = rule.weight {
                state.weight =
                    weight.lowerBound == weight.upperBound
                    ? Self.formatNumber(weight.lowerBound)
                    : "\(Self.formatNumber(weight.lowerBound)) \(Self.formatNumber(weight.upperBound))"
            }
            if let width = rule.width {
                state.stretch =
                    width.lowerBound == width.upperBound
                    ? "\(Self.formatNumber(width.lowerBound))%"
                    : "\(Self.formatNumber(width.lowerBound))% \(Self.formatNumber(width.upperBound))%"
            }
            guard let facePrototype = JSHostSlot("fontFacePrototype")[bridge.window] else { continue }
            if case .object(let proto) = facePrototype {
                let faceObject = bridge.context.makeHostObject(prototype: proto)
                faceObject.hostState = state
                state.object = faceObject
                add(state)
            }
        }
    }

    private static func formatNumber(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}

private final class FontFaceSetCursor: JSReferenceHolder {
    private(set) var snapshot: [JSObject]
    let method: String
    var index = 0

    init(snapshot: [JSObject], method: String) {
        self.snapshot = snapshot
        self.method = method
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        snapshot.claimStorage()
        for object in snapshot { graph.visit(.object(object)) }
    }
}

extension ScriptBridge {
    private static let fontFaceSetLoadEventPrototypeSlot = JSHostSlot("fontFaceSetLoadEventPrototype")
    private static let fontFaceSetLoadEventFacesSlot = JSHostSlot("fontFaceSetLoadEventFaces")

    private func frozenFontFaceArray(_ values: [JSValue]) throws -> JSValue {
        let array = try context.makeArray(values)
        if let objectGlobal = context.globalObject["Object"],
            let freeze = try? context.property("freeze", of: objectGlobal),
            let callback = try? context.callback(from: freeze)
        {
            return try context.invoke(callback, arguments: [array])
        }
        return array
    }

    func dispatchFontFaceSetLoadEvent(
        _ event: DOMEvent,
        on target: JSObject,
        fontFaces: [JSValue]
    ) throws {
        guard case .object(let prototype) = Self.fontFaceSetLoadEventPrototypeSlot[context.globalObject]
        else { return }
        let frozen = try frozenFontFaceArray(fontFaces)
        try events.dispatch(event, on: target, prototype: prototype) { eventObject in
            Self.fontFaceSetLoadEventFacesSlot[eventObject] = frozen
        }
    }

    func installFontLoadingAPI(on documentPrototype: JSHostInterface) {
        let fontFaceSetSlot = JSHostSlot("fonts")
        let faceInterface = context.installHostInterface("FontFace", length: 2) {
            [weak self] object, arguments in
            guard let self else { return }
            guard arguments.count >= 2 else {
                throw JSError.type("FontFace constructor requires family and source arguments")
            }
            let family = try context.string(arguments[0])
            let sourceValue = arguments[1]
            let state: ScriptFontFace
            if case .object = sourceValue {
                let bytes = try context.bufferSourceBytes(
                    sourceValue,
                    operation: "FontFace constructor",
                    detachedAsEmpty: false
                )
                state = ScriptFontFace(
                    family: family,
                    sources: [],
                    binaryData: Data(bytes)
                )
            } else {
                let sourceText = try context.string(sourceValue)
                state = ScriptFontFace(family: family, sources: FontFaceSource.parse(sourceText))
            }

            if let descriptors = arguments.dropFirst(2).first {
                switch descriptors {
                case .undefined, .null:
                    break
                case .object:
                    if case .undefined = try context.property("display", of: descriptors) {
                    } else {
                        state.display = try context.string(context.property("display", of: descriptors))
                    }
                    if case .undefined = try context.property("featureSettings", of: descriptors) {
                    } else {
                        state.featureSettings = try ScriptFontFace.checked(
                            context.string(context.property("featureSettings", of: descriptors)),
                            as: "font-feature-settings"
                        )
                    }
                    if case .undefined = try context.property("variationSettings", of: descriptors) {
                    } else {
                        state.variationSettings = try ScriptFontFace.checked(
                            context.string(context.property("variationSettings", of: descriptors)),
                            as: "font-variation-settings"
                        )
                    }
                    if case .undefined = try context.property("stretch", of: descriptors) {
                    } else {
                        state.stretch = try context.string(context.property("stretch", of: descriptors))
                    }
                    if case .undefined = try context.property("style", of: descriptors) {
                    } else {
                        state.style = try ScriptFontFace.checked(
                            context.string(context.property("style", of: descriptors)),
                            as: "font-style"
                        )
                    }
                    if case .undefined = try context.property("unicodeRange", of: descriptors) {
                    } else {
                        let rawRange = try context.string(
                            context.property("unicodeRange", of: descriptors)
                        )
                        guard let normalized = FontFaceRule.serializedUnicodeRange(rawRange) else {
                            throw JSHostException("SyntaxError", "Invalid unicode-range descriptor")
                        }
                        state.unicodeRange = normalized
                    }
                    if case .undefined = try context.property("variant", of: descriptors) {
                    } else {
                        state.variant = try context.string(context.property("variant", of: descriptors))
                    }
                    if case .undefined = try context.property("weight", of: descriptors) {
                    } else {
                        state.weight = try context.string(context.property("weight", of: descriptors))
                    }
                    for metric in ScriptFontFace.metricDescriptors {
                        let value = try context.property(metric.member, of: descriptors)
                        if case .undefined = value { continue }
                        try state.setMetric(metric.descriptor, to: context.string(value))
                    }
                default:
                    throw JSError.type("FontFace descriptors must be an object")
                }
            }

            object.hostState = state
            state.object = object
        }

        JSHostSlot("fontFacePrototype")[window] = .object(faceInterface.prototype)

        func requireFontFace(_ value: JSValue?) throws -> ScriptFontFace {
            guard case .object(let object) = value, let state = object.hostState as? ScriptFontFace else {
                throw JSError.type("Expected a FontFace")
            }
            return state
        }

        func installDescriptor(
            _ name: String,
            get: @escaping (ScriptFontFace) -> String,
            set: @escaping (ScriptFontFace, String) throws -> Void
        ) {
            faceInterface.accessor(
                name,
                get: { receiver in .string(get(try requireFontFace(receiver))) },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let face = try requireFontFace(receiver)
                    try set(face, context.string(value))
                    face.descriptorsDidChange()
                }
            )
        }

        for metric in ScriptFontFace.metricDescriptors {
            installDescriptor(
                metric.member,
                get: { $0.metric(metric.descriptor) ?? metric.initial },
                set: { try $0.setMetric(metric.descriptor, to: $1) }
            )
        }
        installDescriptor("family", get: \.family) { $0.family = $1 }
        installDescriptor("style", get: \.style) {
            $0.style = try ScriptFontFace.checked($1, as: "font-style")
        }
        installDescriptor("weight", get: \.weight) { $0.weight = $1 }
        installDescriptor("stretch", get: \.stretch) { $0.stretch = $1 }
        installDescriptor("unicodeRange", get: \.unicodeRange) { face, value in
            guard let normalized = FontFaceRule.serializedUnicodeRange(value) else {
                throw JSHostException("SyntaxError", "Invalid unicode-range descriptor")
            }
            face.unicodeRange = normalized
        }
        installDescriptor("variant", get: \.variant) { $0.variant = $1 }
        installDescriptor("featureSettings", get: \.featureSettings) {
            $0.featureSettings = try ScriptFontFace.checked($1, as: "font-feature-settings")
        }
        installDescriptor("variationSettings", get: \.variationSettings) {
            $0.variationSettings = try ScriptFontFace.checked($1, as: "font-variation-settings")
        }
        installDescriptor("display", get: \.display) { $0.display = $1 }

        faceInterface.getter("status") { receiver in
            .string(try requireFontFace(receiver).status.rawValue)
        }
        faceInterface.getter("loaded") { [weak self] receiver in
            guard let self else { return .undefined }
            let face = try requireFontFace(receiver)
            if let existing = face.loadedPromise { return existing.value }
            let created = try context.makePromise(handled: true)
            face.loadedPromise = created
            return created.value
        }
        faceInterface.method("load", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return try requireFontFace(receiver).startLoad(in: self)
        }

        func requireFontFaceSet(_ value: JSValue?) throws -> ScriptFontFaceSet {
            guard case .object(let object) = value, let state = object.hostState as? ScriptFontFaceSet
            else {
                throw JSError.type("Expected a FontFaceSet")
            }
            return state
        }

        let iteratorInterface = context.makeHostIteratorPrototype("FontFaceSet Iterator")
        iteratorInterface.method("next", length: 0) { [weak self] receiver, _ in
            guard let self, case .object(let object) = receiver,
                let cursor = object.hostState as? FontFaceSetCursor
            else {
                throw JSError.type("Expected a FontFaceSet iterator")
            }
            let result = try context.makeObject()
            if cursor.index < cursor.snapshot.count {
                let value = JSValue.object(cursor.snapshot[cursor.index])
                cursor.index += 1
                result["done"] = .boolean(false)
                if cursor.method == "entries" {
                    result["value"] = try context.makeArray([value, value])
                } else {
                    result["value"] = value
                }
                return .object(result)
            }
            result["done"] = .boolean(true)
            result["value"] = .undefined
            return .object(result)
        }
        let iteratorPrototype = iteratorInterface.prototype

        let setPrototype = context.installHostInterface(
            "FontFaceSet",
            inheriting: events.targetPrototype
        ) { [weak self] setInterface in
            setInterface.eventHandlers(["loading", "loadingdone", "loadingerror"], requireFontFaceSet)
            setInterface.getter("status") { receiver in
                .string(try requireFontFaceSet(receiver).status)
            }
            setInterface.getter("size") { receiver in
                .number(Double(try requireFontFaceSet(receiver).size))
            }
            setInterface.getter("ready") { [weak self] receiver in
                guard let self else { return .undefined }
                return try requireFontFaceSet(receiver).ready(in: context)
            }
            setInterface.method("add", length: 1) { receiver, arguments in
                let set = try requireFontFaceSet(receiver)
                let face = try requireFontFace(arguments.first)
                set.add(face)
                return receiver
            }
            setInterface.method("delete", length: 1) { receiver, arguments in
                let set = try requireFontFaceSet(receiver)
                let face = try requireFontFace(arguments.first)
                return .boolean(set.delete(face))
            }
            setInterface.method("clear", length: 0) { receiver, _ in
                try requireFontFaceSet(receiver).clear()
                return .undefined
            }
            setInterface.method("has", length: 1) { receiver, arguments in
                let set = try requireFontFaceSet(receiver)
                let face = try requireFontFace(arguments.first)
                return .boolean(set.has(face))
            }
            setInterface.method("forEach", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let set = try requireFontFaceSet(receiver)
                let callback = try context.callback(from: arguments.first ?? .undefined)
                let thisArg = arguments.dropFirst().first ?? .undefined
                for face in set.snapshotFaces() {
                    try context.hostIterationStep()
                    let value = JSValue.object(face)
                    _ = try context.invokeCallback(
                        callback,
                        this: thisArg,
                        arguments: [value, value, receiver]
                    )
                }
                return .undefined
            }
            for method in ["values", "keys", "entries"] {
                setInterface.method(method, length: 0) { [weak self] receiver, _ in
                    guard let self else { return .undefined }
                    let set = try requireFontFaceSet(receiver)
                    let iterator = context.makeHostObject(prototype: iteratorPrototype)
                    iterator.hostState = FontFaceSetCursor(snapshot: set.snapshotFaces(), method: method)
                    return .object(iterator)
                }
            }
            self?.context.installIterator(on: setInterface.prototype, method: "values")

            setInterface.method("check", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let set = try requireFontFaceSet(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("FontFaceSet.check requires a font specification")
                }
                let fontSpec = try context.string(first)
                guard let spec = ParsedFontSpec.parse(fontSpec) else {
                    throw JSHostException("SyntaxError", "Invalid font specification")
                }
                let text: String?
                if let second = arguments.dropFirst().first, case .undefined = second {
                    text = nil
                } else if let second = arguments.dropFirst().first {
                    text = try context.string(second)
                } else {
                    text = nil
                }
                let matches = set.matching(spec: spec, text: text)
                return .boolean(matches.allSatisfy { $0.status == .loaded })
            }

            setInterface.method("load", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let set = try requireFontFaceSet(receiver)
                let promise = try context.makePromise(handled: true)
                guard let first = arguments.first else {
                    try context.reject(promise, typeError: "FontFaceSet.load requires a font specification")
                    return promise.value
                }
                let fontSpec = try context.string(first)
                guard let spec = ParsedFontSpec.parse(fontSpec) else {
                    try context.reject(
                        promise,
                        because: JSHostException("SyntaxError", "Invalid font specification")
                    )
                    return promise.value
                }
                let text: String?
                if let second = arguments.dropFirst().first, case .undefined = second {
                    text = nil
                } else if let second = arguments.dropFirst().first {
                    text = try context.string(second)
                } else {
                    text = nil
                }
                let matches = set.matching(spec: spec, text: text)
                guard !matches.isEmpty else {
                    try context.resolve(promise, with: context.makeArray([]))
                    return promise.value
                }

                final class Batch {
                    var remaining: Int
                    var loaded: [ScriptFontFace] = []
                    var settled = false
                    init(count: Int) { self.remaining = count }
                }
                let batch = Batch(count: matches.count)
                for face in matches {
                    try face.startLoad(in: self)
                    try face.whenSettled(in: context) { [weak self] result in
                        guard let self, !batch.settled else { return }
                        switch result {
                        case .success(let loadedFace):
                            batch.loaded.append(loadedFace)
                            batch.remaining -= 1
                            if batch.remaining == 0 {
                                batch.settled = true
                                let values = batch.loaded.compactMap { $0.object.map(JSValue.object) }
                                try context.resolve(promise, with: context.makeArray(values))
                            }
                        case .failure(let error):
                            batch.settled = true
                            try context.reject(promise, because: error)
                        }
                    }
                }
                return promise.value
            }
        }

        let loadEventInterface = context.installHostInterface(
            "FontFaceSetLoadEvent",
            length: 1,
            inheriting: events.eventPrototype
        ) { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            var faces: [JSValue] = []
            if case .object = options {
                let raw = try context.property("fontfaces", of: options)
                if case .undefined = raw {
                    // Defaults to an empty FrozenArray.
                } else {
                    guard
                        try context.forEachIterable(
                            raw,
                            { item in
                                _ = try requireFontFace(item)
                                faces.append(item)
                            }
                        )
                    else {
                        throw JSError.type("FontFaceSetLoadEventInit.fontfaces must be iterable")
                    }
                }
            }
            Self.fontFaceSetLoadEventFacesSlot[object] = try frozenFontFaceArray(faces)
        }
        loadEventInterface.getter("fontfaces") { receiver in
            guard case .object(let object) = receiver,
                let value = Self.fontFaceSetLoadEventFacesSlot[object]
            else {
                throw JSError.type("Expected a FontFaceSetLoadEvent")
            }
            return value
        }
        Self.fontFaceSetLoadEventPrototypeSlot[context.globalObject] = .object(loadEventInterface.prototype)

        documentPrototype.getter("fonts") { [weak self] receiver in
            guard let self, case .object(let docObject) = receiver else {
                throw JSError.type("Expected a Document")
            }
            let owner = try wrappedParent(receiver, as: .document)
            if let existing = fontFaceSetSlot[docObject] { return existing }
            let setObject = context.makeHostObject(prototype: setPrototype)
            let state = ScriptFontFaceSet(bridge: self, listeners: eventListeners.forSingleTarget())
            state.object = setObject
            setObject.hostState = state
            if owner === document { documentFontFaces = state }
            fontFaceSetSlot[docObject] = .object(setObject)
            return .object(setObject)
        }
    }
}
