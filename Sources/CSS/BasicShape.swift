import CoreGraphics
import DOM

/// A `clip-path` with a basic shape (CSS Shapes 2 §3) or a lone reference box. Lengths stay CSS values
/// until the reference box and the font of the element are available.
package struct CSSClipPath: Equatable, Sendable {
    package enum ReferenceBox: Equatable, Sendable {
        case margin, border, halfBorder, padding, content

        fileprivate init?(_ value: String) {
            switch value {
            case "margin-box": self = .margin
            case "border-box", "stroke-box", "view-box": self = .border
            case "half-border-box": self = .halfBorder
            case "padding-box": self = .padding
            case "content-box", "fill-box": self = .content
            default: return nil
            }
        }
    }

    /// Coordinates from the start of the reference box, with keywords and distances from the far edge as
    /// percentages.
    package struct Point: Equatable, Sendable {
        package let x: String
        package let y: String
        fileprivate let specified: String

        fileprivate init?(position tokens: [String]) {
            guard let position = CSSPosition(tokens) else { return nil }
            (x, y) = position.lengths
            specified = splitWhitespace(position.text).map(withZeroUnit).joined(separator: " ")
        }

        fileprivate init?(pair tokens: [String]) {
            guard tokens.count == 2, tokens.allSatisfy({ isLengthOrPercentage($0) }) else { return nil }
            x = withZeroUnit(tokens[0])
            y = withZeroUnit(tokens[1])
            specified = x + " " + y
        }

        fileprivate static let center = Point(position: ["center"])!
    }

    package struct Inset: Equatable, Sendable {
        /// Top, right, bottom and left.
        package let edges: [String]
        /// Horizontal and vertical radii of the corners, clockwise from the top left.
        package let radii: (x: [String], y: [String])?
        /// The function as written. `rect()` and `xywh()` compute to `inset()`.
        fileprivate let specified: String

        package static func == (a: Self, b: Self) -> Bool {
            a.edges == b.edges && a.radii?.x == b.radii?.x && a.radii?.y == b.radii?.y
        }
    }

    package struct Ellipse: Equatable, Sendable {
        package let isCircle: Bool
        /// One radius of a circle, or two radii of an ellipse. A side keyword or a length.
        package let radii: [String]
        package let center: Point
        fileprivate let omitsRadii: Bool
        fileprivate let omitsCenter: Bool
    }

    package enum Command: Equatable, Sendable {
        /// The point is relative to the end of the previous command unless it is absolute.
        package struct Target: Equatable, Sendable {
            package let point: Point
            package let isAbsolute: Bool
        }

        package struct Control: Equatable, Sendable {
            package enum Origin: String, Sendable { case origin, start, end }
            package let point: Point
            package let from: Origin
            fileprivate let suffix: String
        }

        package struct Arc: Equatable, Sendable {
            package let radii: [String]
            package let isClockwise: Bool
            package let isLarge: Bool
            package let rotation: Double
        }

        case move(Target)
        case line(Target)
        case horizontal(String, isAbsolute: Bool, specified: String)
        case vertical(String, isAbsolute: Bool, specified: String)
        case curve(Target, Control, Control?)
        case smooth(Target, Control?)
        case arc(Target, Arc)
        case close
    }

    package enum Shape: Equatable, Sendable {
        case box
        case inset(Inset)
        case ellipse(Ellipse)
        case polygon([Point], evenOdd: Bool)
        case path(SVGPathSegments, evenOdd: Bool)
        case commands([Command], from: Point, evenOdd: Bool)
        case url(String)
    }

    package let shape: Shape
    package let reference: ReferenceBox
    /// The keyword of a reference box other than the default `border-box`.
    package let referenceToken: String?

    package init?(_ value: String) {
        let components = splitWhitespace(value)
        guard (1...2).contains(components.count) else { return nil }
        var shape: Shape?
        var reference: ReferenceBox?
        var token: String?
        for component in components {
            let keyword = component.asciiLowercased
            if let box = ReferenceBox(keyword) {
                guard reference == nil else { return nil }
                reference = box
                token = keyword
            } else {
                guard shape == nil, let parsed = Self.shape(component) else { return nil }
                shape = parsed
            }
        }
        self.shape = shape ?? .box
        self.reference = reference ?? .border
        referenceToken = token == "border-box" ? nil : token
    }

    /// Parses CSS Images 4 `object-view-box` (`inset() | rect() | xywh()` without `round`).
    package static func objectViewBox(_ value: String) -> Inset? {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        guard !trimmed.isEmpty, trimmed.asciiLowercased != "none" else { return nil }
        guard let open = trimmed.firstIndex(of: "("),
            matchingParen(in: trimmed, from: open) == trimmed.index(before: trimmed.endIndex)
        else { return nil }
        let name = String(trimmed[..<open]).asciiLowercased
        guard name == "inset" || name == "rect" || name == "xywh" else { return nil }
        guard let parsed = shape(trimmed), case .inset(let inset) = parsed, inset.radii == nil else {
            return nil
        }
        return inset
    }

    fileprivate static func parseShapeOutsideFunction(_ function: String) -> CSSShapeOutside.Shape? {
        guard let open = function.firstIndex(of: "("),
            matchingParen(in: function, from: open) == function.index(before: function.endIndex)
        else { return nil }
        let name = String(function[..<open]).asciiLowercased
        let arguments = String(function[function.index(after: open)...].dropLast()).asciiLowercased
        switch name {
        case "inset":
            guard case .inset(let value)? = inset(arguments) else { return nil }
            return .inset(value)
        case "rect":
            guard case .inset(let value)? = rect(arguments) else { return nil }
            return .inset(value)
        case "xywh":
            guard case .inset(let value)? = xywh(arguments) else { return nil }
            return .inset(value)
        case "circle":
            guard case .ellipse(let value)? = ellipse(arguments, isCircle: true) else { return nil }
            return .ellipse(value)
        case "ellipse":
            guard case .ellipse(let value)? = ellipse(arguments, isCircle: false) else { return nil }
            return .ellipse(value)
        case "polygon":
            guard case .polygon(let points, let evenOdd)? = polygon(arguments) else { return nil }
            return .polygon(points, evenOdd: evenOdd)
        default:
            return nil
        }
    }

    fileprivate init(shapeOutside: CSSShapeOutside) {
        switch shapeOutside.shape {
        case .box: self.shape = .box
        case .inset(let inset): self.shape = .inset(inset)
        case .ellipse(let ellipse): self.shape = .ellipse(ellipse)
        case .polygon(let points, let evenOdd): self.shape = .polygon(points, evenOdd: evenOdd)
        case .image: self.shape = .box
        }
        switch shapeOutside.reference {
        case .marginBox: self.reference = .margin
        case .borderBox: self.reference = .border
        case .paddingBox: self.reference = .padding
        case .contentBox: self.reference = .content
        }
        self.referenceToken = nil
    }

    // MARK: - Parsing

    private static func shape(_ function: String) -> Shape? {
        guard let open = function.firstIndex(of: "("),
            matchingParen(in: function, from: open) == function.index(before: function.endIndex)
        else { return nil }
        let body = String(function[function.index(after: open)...].dropLast())
        let name = String(function[..<open]).asciiLowercased
        if name == "path" { return path(body) }
        if name == "url" { return url(body) }
        let arguments = body.asciiLowercased
        switch name {
        case "inset": return inset(arguments)
        case "rect": return rect(arguments)
        case "xywh": return xywh(arguments)
        case "circle": return ellipse(arguments, isCircle: true)
        case "ellipse": return ellipse(arguments, isCircle: false)
        case "polygon": return polygon(arguments)
        case "shape": return commands(arguments)
        default: return nil
        }
    }

    private static func inset(_ arguments: String) -> Shape? {
        rounded(arguments) { tokens in
            guard (1...4).contains(tokens.count), tokens.allSatisfy(CSSLength.accepts) else { return nil }
            let edges = expandedQuad(tokens)
            return (edges, "inset(" + collapsedQuad(edges).joined(separator: " "))
        }
    }

    /// CSS Shapes 1 §3.1. Both functions describe an inset from the reference box.
    private static func rect(_ arguments: String) -> Shape? {
        rounded(arguments) { tokens in
            guard tokens.count == 4,
                tokens.allSatisfy({ $0 == "auto" || CSSLength.accepts($0) })
            else { return nil }
            func far(_ edge: String) -> String { edge == "auto" ? "0%" : "calc(100% - \(edge))" }
            func near(_ edge: String) -> String { edge == "auto" ? "0%" : edge }
            return (
                [near(tokens[0]), far(tokens[1]), far(tokens[2]), near(tokens[3])],
                "rect(" + tokens.joined(separator: " ")
            )
        }
    }

    private static func xywh(_ arguments: String) -> Shape? {
        rounded(arguments) { tokens in
            guard tokens.count == 4, tokens[..<2].allSatisfy(CSSLength.accepts),
                tokens[2...].allSatisfy({ isLengthOrPercentage($0, allowNegative: false) })
            else { return nil }
            let (x, y, width, height) = (tokens[0], tokens[1], tokens[2], tokens[3])
            return (
                [y, "calc(100% - \(x) - \(width))", "calc(100% - \(y) - \(height))", x],
                "xywh(" + tokens.joined(separator: " ")
            )
        }
    }

    private static func rounded(
        _ arguments: String,
        edges parse: ([String]) -> (edges: [String], specified: String)?
    ) -> Shape? {
        let tokens = splitWhitespace(arguments)
        let round = tokens.firstIndex(of: "round")
        guard let (edges, text) = parse(tokens[..<(round ?? tokens.count)].map(withZeroUnit)) else {
            return nil
        }
        guard let round else { return .inset(Inset(edges: edges, radii: nil, specified: text + ")")) }
        let axes = CSSComponentScanner.splitTopLevel(
            tokens[(round + 1)...].joined(separator: " "),
            separator: "/",
            keepEmptyLast: true
        ).map { splitWhitespace($0).map(withZeroUnit) }
        guard (1...2).contains(axes.count),
            axes.allSatisfy({ axis in
                (1...4).contains(axis.count)
                    && axis.allSatisfy { isLengthOrPercentage($0, allowNegative: false) }
            })
        else { return nil }
        let radii = (x: expandedQuad(axes[0]), y: expandedQuad(axes.last!))
        return .inset(Inset(edges: edges, radii: radii, specified: text + roundText(radii) + ")"))
    }

    private static func ellipse(_ arguments: String, isCircle: Bool) -> Shape? {
        let tokens = splitWhitespace(arguments)
        let at = tokens.firstIndex(of: "at")
        let radii = tokens[..<(at ?? tokens.count)].map(withZeroUnit)
        let count = isCircle ? 1 : 2
        guard radii.isEmpty || radii.count == count,
            radii.allSatisfy({
                $0 == "closest-side" || $0 == "farthest-side"
                    || isLengthOrPercentage($0, allowNegative: false)
            })
        else { return nil }
        var center = Point.center
        if let at {
            guard let point = Point(position: Array(tokens[(at + 1)...])) else { return nil }
            center = point
        }
        return .ellipse(
            Ellipse(
                isCircle: isCircle,
                radii: radii.isEmpty ? Array(repeating: "closest-side", count: count) : radii,
                center: center,
                omitsRadii: radii.isEmpty,
                omitsCenter: at == nil
            )
        )
    }

    private static func fillRule(_ keyword: String) -> Bool? {
        keyword == "evenodd" ? true : keyword == "nonzero" ? false : nil
    }

    private static func polygon(_ arguments: String) -> Shape? {
        var vertices = CSSComponentScanner.splitTopLevel(arguments, separator: ",", keepEmptyLast: true)
        let rule = vertices.first.flatMap(fillRule)
        if rule != nil { vertices.removeFirst() }
        let points = vertices.compactMap { Point(pair: splitWhitespace($0)) }
        guard !points.isEmpty, points.count == vertices.count else { return nil }
        return .polygon(points, evenOdd: rule ?? false)
    }

    private static func path(_ arguments: String) -> Shape? {
        var parts = CSSComponentScanner.splitTopLevel(arguments, separator: ",", keepEmptyLast: true)
        let rule = parts.first.flatMap { fillRule($0.asciiLowercased) }
        if rule != nil { parts.removeFirst() }
        guard parts.count == 1, let quote = parts[0].first, quote == "\"" || quote == "'",
            let string = quotedString(in: parts[0], from: parts[0].startIndex),
            string.end == parts[0].endIndex, let segments = SVGPathSegments(string.value)
        else { return nil }
        return .path(segments, evenOdd: rule ?? false)
    }

    private static func url(_ body: String) -> Shape? {
        let trimmed = body.trimmingCharacters(in: .cssWhitespace)
        guard !trimmed.isEmpty else { return nil }
        let value: String
        if let first = trimmed.first, first == "\"" || first == "'" {
            guard let string = quotedString(in: trimmed, from: trimmed.startIndex),
                string.end == trimmed.endIndex
            else { return nil }
            value = string.value
        } else {
            guard !trimmed.contains(where: { isCSSWhitespace($0) || $0 == "(" || $0 == ")" }) else {
                return nil
            }
            value = trimmed
        }
        guard !value.isEmpty else { return nil }
        return .url(value)
    }

    /// CSS Shapes 2 §3.4.
    private static func commands(_ arguments: String) -> Shape? {
        var parts = CSSComponentScanner.splitTopLevel(arguments, separator: ",", keepEmptyLast: true)
        guard parts.count >= 2 else { return nil }
        var start = splitWhitespace(parts.removeFirst())
        let rule = start.first.flatMap(fillRule)
        if rule != nil { start.removeFirst() }
        guard start.first == "from", let from = Point(position: Array(start.dropFirst())) else { return nil }
        let commands = parts.compactMap(Command.init)
        guard commands.count == parts.count else { return nil }
        return .commands(commands, from: from, evenOdd: rule ?? false)
    }
}

extension CSSClipPath.Command {
    fileprivate init?(_ source: String) {
        let halves = CSSComponentScanner.splitTopLevel(source, separator: "/", keepEmptyLast: true)
        guard (1...2).contains(halves.count) else { return nil }
        var tokens = splitWhitespace(halves[0])[...]
        guard let name = tokens.popFirst() else { return nil }
        if name == "close" {
            guard tokens.isEmpty, halves.count == 1 else { return nil }
            self = .close
            return
        }
        guard let mode = tokens.popFirst(), mode == "to" || mode == "by" else { return nil }
        let isAbsolute = mode == "to"

        if name == "hline" || name == "vline" {
            guard tokens.count == 1, halves.count == 1, let token = tokens.first.map(withZeroUnit) else {
                return nil
            }
            let keywords =
                name == "hline"
                ? ["left": "0%", "center": "50%", "right": "100%", "x-start": "0%", "x-end": "100%"]
                : ["top": "0%", "center": "50%", "bottom": "100%", "y-start": "0%", "y-end": "100%"]
            let keyword = isAbsolute ? keywords[token] : nil
            guard keyword != nil || CSSLength.accepts(token) else { return nil }
            let value = keyword ?? token
            self =
                name == "hline"
                ? .horizontal(value, isAbsolute: isAbsolute, specified: token)
                : .vertical(value, isAbsolute: isAbsolute, specified: token)
            return
        }

        func take(until keyword: String) -> [String] {
            let end = tokens.firstIndex(of: keyword) ?? tokens.endIndex
            defer { tokens = tokens[end...].dropFirst() }
            return Array(tokens[..<end])
        }
        func target(_ tokens: [String]) -> Target? {
            (isAbsolute ? CSSClipPath.Point(position: tokens) : CSSClipPath.Point(pair: tokens))
                .map { Target(point: $0, isAbsolute: isAbsolute) }
        }
        func control(_ tokens: [String]) -> Control? {
            let from = tokens.firstIndex(of: "from")
            let coordinates = Array(tokens[..<(from ?? tokens.count)])
            // A position is relative to the reference box, so it has no origin of its own.
            let standard = isAbsolute ? Control.Origin.origin : .start
            guard let from else {
                return
                    (isAbsolute
                    ? CSSClipPath.Point(position: coordinates) : CSSClipPath.Point(pair: coordinates))
                    .map { Control(point: $0, from: standard, suffix: "") }
            }
            guard tokens.count == from + 2, let origin = Control.Origin(rawValue: tokens[from + 1]),
                let point = CSSClipPath.Point(pair: coordinates)
            else { return nil }
            return Control(
                point: point,
                from: origin,
                suffix: origin == standard ? "" : " from " + origin.rawValue
            )
        }

        switch name {
        case "move", "line":
            guard halves.count == 1, let end = target(Array(tokens)) else { return nil }
            self = name == "move" ? .move(end) : .line(end)
        case "curve":
            guard tokens.contains("with"), let end = target(take(until: "with")),
                let first = control(Array(tokens))
            else { return nil }
            var second: Control?
            if halves.count == 2 {
                second = control(splitWhitespace(halves[1]))
                guard second != nil else { return nil }
            }
            self = .curve(end, first, second)
        case "smooth":
            let hasControl = tokens.contains("with")
            guard halves.count == 1, let end = target(take(until: "with")) else { return nil }
            let point = hasControl ? control(Array(tokens)) : nil
            guard !hasControl || point != nil else { return nil }
            self = .smooth(end, point)
        case "arc":
            let options = ["of", "cw", "ccw", "large", "small", "rotate"]
            let split = tokens.firstIndex(where: options.contains) ?? tokens.endIndex
            guard halves.count == 1, let end = target(Array(tokens[..<split])) else { return nil }
            tokens = tokens[split...]
            var radii: [String] = []
            var isClockwise: Bool?
            var isLarge: Bool?
            var rotation: Double?
            while let option = tokens.popFirst() {
                switch option {
                case "of" where radii.isEmpty:
                    while radii.count < 2, let radius = tokens.first,
                        isLengthOrPercentage(radius, allowNegative: false)
                    {
                        radii.append(withZeroUnit(radius))
                        tokens.removeFirst()
                    }
                    guard !radii.isEmpty else { return nil }
                case "cw" where isClockwise == nil, "ccw" where isClockwise == nil:
                    isClockwise = option == "cw"
                case "large" where isLarge == nil, "small" where isLarge == nil:
                    isLarge = option == "large"
                case "rotate" where rotation == nil:
                    guard let angle = tokens.popFirst().flatMap({ cssAngle($0) }) else { return nil }
                    rotation = angle
                default: return nil
                }
            }
            guard !radii.isEmpty else { return nil }
            self = .arc(
                end,
                Arc(
                    radii: radii,
                    isClockwise: isClockwise ?? false,
                    isLarge: isLarge ?? false,
                    rotation: rotation ?? 0
                )
            )
        default: return nil
        }
    }
}

// MARK: - Serialization and interpolation

extension CSSClipPath {
    fileprivate enum Part: Equatable {
        case text(String)
        case length(String, allowsNegative: Bool)
        case point(Point)
        case coordinate(String, specified: String)
        case number(Double)
    }

    /// The parts of every shape except `inset()`. Two shapes with the same text between equal kinds of
    /// parts can be interpolated.
    private func parts(omittingDefaults: Bool) -> [Part] {
        switch shape {
        case .box, .inset: return []
        case .ellipse(let ellipse):
            var result: [Part] = [.text(ellipse.isCircle ? "circle(" : "ellipse(")]
            if !omittingDefaults || !ellipse.omitsRadii {
                for (index, radius) in ellipse.radii.enumerated() {
                    if index > 0 { result.append(.text(" ")) }
                    result.append(
                        radius.hasSuffix("-side") ? .text(radius) : .length(radius, allowsNegative: false)
                    )
                }
            }
            if !omittingDefaults || !ellipse.omitsCenter {
                result += [.text(result.count > 1 ? " at " : "at "), .point(ellipse.center)]
            }
            return result + [.text(")")]
        case .polygon(let points, let evenOdd):
            var result: [Part] = [.text(evenOdd ? "polygon(evenodd" : "polygon(")]
            for (index, point) in points.enumerated() {
                result += [.text(index > 0 || evenOdd ? ", " : ""), .point(point)]
            }
            return result + [.text(")")]
        case .path(let segments, let evenOdd):
            var result: [Part] = [.text(evenOdd ? "path(evenodd, \"" : "path(\"")]
            for (index, segment) in segments.absolute.enumerated() {
                result.append(.text((index > 0 ? " " : "") + String(segment.command)))
                for (position, value) in segment.values.enumerated() {
                    result.append(.text(" "))
                    let isFlag = segment.command == "A" && (position == 3 || position == 4)
                    result.append(isFlag ? .text(value == 0 ? "0" : "1") : .number(value))
                }
            }
            return result + [.text("\")")]
        case .commands(let commands, let from, let evenOdd):
            var result: [Part] = [.text(evenOdd ? "shape(evenodd from " : "shape(from "), .point(from)]
            for command in commands { result += [.text(", ")] + command.parts }
            return result + [.text(")")]
        case .url(let value):
            return [.text("url(\(value))")]
        }
    }

    private func finished(_ text: String) -> String {
        guard let referenceToken else { return text }
        return shape == .box ? referenceToken : text + " " + referenceToken
    }

    /// The specified value.
    package var text: String {
        switch shape {
        case .box: return referenceToken ?? "border-box"
        case .inset(let inset): return finished(inset.specified)
        case .path(let segments, let evenOdd):
            return finished((evenOdd ? "path(evenodd, \"" : "path(\"") + segments.text + "\")")
        case .url(let value):
            return finished("url(\(value))")
        default:
            return finished(
                parts(omittingDefaults: true).map { part in
                    switch part {
                    case .text(let text), .length(let text, _), .coordinate(_, let text): text
                    case .point(let point): point.specified
                    case .number(let value): cssOMNumber(value)
                    }
                }.joined()
            )
        }
    }

    /// The computed value, with absolute lengths.
    func computed(_ context: CSSInterpolationContext) -> String {
        func absolute(_ value: String, allowsNegative: Bool = true) -> String {
            // A zero percentage stays a percentage.
            if value == "0%" { return value }
            return CSSInterpolation.interpolateLengthPercent(
                from: value,
                to: value,
                progress: 0,
                nonNegative: !allowsNegative,
                context: context
            ) ?? value
        }
        switch shape {
        case .box, .url: return text
        case .inset(let inset):
            return finished(
                Self.insetText(
                    inset.edges.map { absolute($0) },
                    radii: inset.radii.map { radii in
                        (
                            radii.x.map { absolute($0, allowsNegative: false) },
                            radii.y.map { absolute($0, allowsNegative: false) }
                        )
                    }
                )
            )
        default:
            return finished(
                parts(omittingDefaults: true).map { part in
                    switch part {
                    case .text(let text): text
                    case .length(let value, let allowsNegative):
                        absolute(value, allowsNegative: allowsNegative)
                    case .coordinate(let value, _): absolute(value)
                    case .point(let point): absolute(point.x) + " " + absolute(point.y)
                    case .number(let value): cssOMNumber(value)
                    }
                }.joined()
            )
        }
    }

    /// CSS Shapes 1 §3.4. Returns nil for shapes that have no common form.
    func combined(
        with other: CSSClipPath,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        guard referenceToken == other.referenceToken else { return nil }
        if case .add = operation {
            // The path data string has interpolation rules but no addition operation.
            if case .path = shape { return nil }
            if case .ellipse(let ellipse) = shape, ellipse.radii.contains(where: { $0.hasSuffix("-side") }) {
                return nil
            }
        }
        func mix(_ from: String, _ to: String, allowsNegative: Bool = true) -> String? {
            operation.length(from, to, nonNegative: !allowsNegative, context: context)
        }
        func mix(_ from: [String], _ to: [String], allowsNegative: Bool) -> [String]? {
            let values = zip(from, to).compactMap { mix($0, $1, allowsNegative: allowsNegative) }
            return values.count == from.count ? values : nil
        }
        if case .inset(let from) = shape, case .inset(let to) = other.shape {
            guard let edges = mix(from.edges, to.edges, allowsNegative: true) else { return nil }
            var radii: (x: [String], y: [String])?
            if from.radii != nil || to.radii != nil {
                let zeros = ["0px", "0px", "0px", "0px"]
                guard
                    let x = mix(from.radii?.x ?? zeros, to.radii?.x ?? zeros, allowsNegative: false),
                    let y = mix(from.radii?.y ?? zeros, to.radii?.y ?? zeros, allowsNegative: false)
                else { return nil }
                radii = (x, y)
            }
            return finished(Self.insetText(edges, radii: radii))
        }
        // A radius or center that both shapes omit stays omitted.
        var start = parts(omittingDefaults: true)
        var end = other.parts(omittingDefaults: true)
        if start.count != end.count {
            start = parts(omittingDefaults: false)
            end = other.parts(omittingDefaults: false)
        }
        guard !start.isEmpty, start.count == end.count else { return nil }
        var result = ""
        for (from, to) in zip(start, end) {
            switch (from, to) {
            case (.text(let from), .text(let to)):
                guard from == to else { return nil }
                result += from
            case (.length(let from, let allowsNegative), .length(let to, _)):
                guard let value = mix(from, to, allowsNegative: allowsNegative) else { return nil }
                result += value
            case (.coordinate(let from, _), .coordinate(let to, _)):
                guard let value = mix(from, to) else { return nil }
                result += value
            case (.point(let from), .point(let to)):
                guard let x = mix(from.x, to.x), let y = mix(from.y, to.y) else { return nil }
                result += x + " " + y
            case (.number(let from), .number(let to)):
                result += cssOMNumber(operation.number(from, to))
            default: return nil
            }
        }
        return finished(result)
    }

    private static func insetText(_ edges: [String], radii: (x: [String], y: [String])?) -> String {
        "inset(" + collapsedQuad(edges).joined(separator: " ") + (radii.map(roundText) ?? "") + ")"
    }
}

extension CSSClipPath.Command {
    fileprivate var parts: [CSSClipPath.Part] {
        func end(_ name: String, _ target: Target) -> [CSSClipPath.Part] {
            [.text(name + (target.isAbsolute ? " to " : " by ")), .point(target.point)]
        }
        switch self {
        case .move(let target): return end("move", target)
        case .line(let target): return end("line", target)
        case .horizontal(let value, let isAbsolute, let specified):
            return [.text(isAbsolute ? "hline to " : "hline by "), .coordinate(value, specified: specified)]
        case .vertical(let value, let isAbsolute, let specified):
            return [.text(isAbsolute ? "vline to " : "vline by "), .coordinate(value, specified: specified)]
        case .curve(let target, let first, let second):
            var result = end("curve", target) + [.text(" with "), .point(first.point), .text(first.suffix)]
            if let second { result += [.text(" / "), .point(second.point), .text(second.suffix)] }
            return result
        case .smooth(let target, let control):
            guard let control else { return end("smooth", target) }
            return end("smooth", target) + [.text(" with "), .point(control.point), .text(control.suffix)]
        case .arc(let target, let arc):
            var result = end("arc", target) + [.text(" of ")]
            for (index, radius) in arc.radii.enumerated() {
                if index > 0 { result.append(.text(" ")) }
                result.append(.length(radius, allowsNegative: false))
            }
            result.append(.text((arc.isClockwise ? " cw" : "") + (arc.isLarge ? " large" : "")))
            if arc.rotation != 0 { result += [.text(" rotate "), .number(arc.rotation), .text("deg")] }
            return result
        case .close: return [.text("close")]
        }
    }
}

private func withZeroUnit(_ token: String) -> String { cssNumber(token) == 0 ? "0px" : token }

private func collapsedQuad(_ values: [String]) -> [String] {
    if values[3] != values[1] { return values }
    if values[2] != values[0] { return Array(values[..<3]) }
    return Array(values[..<(values[1] == values[0] ? 1 : 2)])
}

/// Sharp corners are the initial value.
private func roundText(_ radii: (x: [String], y: [String])) -> String {
    let isSharp = (radii.x + radii.y).allSatisfy { $0 == "0px" || $0 == "0%" }
    if isSharp { return "" }
    let x = collapsedQuad(radii.x).joined(separator: " ")
    let y = collapsedQuad(radii.y).joined(separator: " ")
    return " round " + (x == y ? x : x + " / " + y)
}

/// CSS Shapes 1 §6.1 `shape-outside`: `none | [ <basic-shape> || <shape-box> ] | <image>`.
/// Unlike `clip-path`, the default reference box for basic shapes is `margin-box`,
/// while `<image>` shapes always use the element's content box and cannot pair with a `<shape-box>`.
package struct CSSShapeOutside: Equatable, Sendable {
    package enum ShapeBox: String, Equatable, Sendable {
        case marginBox = "margin-box"
        case borderBox = "border-box"
        case paddingBox = "padding-box"
        case contentBox = "content-box"
    }

    package enum Shape: Equatable, Sendable {
        case box
        case inset(CSSClipPath.Inset)
        case ellipse(CSSClipPath.Ellipse)
        case polygon([CSSClipPath.Point], evenOdd: Bool)
        case image(String)
    }

    package let shape: Shape
    package let reference: ShapeBox

    package init?(_ value: String) {
        let components = splitWhitespace(value)
        guard (1...2).contains(components.count) else { return nil }
        if components.count == 1, let image = Self.parseImage(components[0]) {
            self.shape = .image(image)
            self.reference = .contentBox
            return
        }
        var parsedShape: Shape?
        var parsedBox: ShapeBox?
        for component in components {
            let keyword = component.asciiLowercased
            if let box = ShapeBox(rawValue: keyword) {
                guard parsedBox == nil else { return nil }
                parsedBox = box
            } else {
                guard parsedShape == nil,
                    let shape = CSSClipPath.parseShapeOutsideFunction(component)
                else { return nil }
                parsedShape = shape
            }
        }
        guard parsedShape != nil || parsedBox != nil else { return nil }
        self.shape = parsedShape ?? .box
        self.reference = parsedBox ?? .marginBox
    }

    private static func parseImage(_ token: String) -> String? {
        guard token.asciiLowercased != "none",
            let open = token.firstIndex(of: "("),
            matchingParen(in: token, from: open) == token.index(before: token.endIndex)
        else { return nil }
        let name = String(token[..<open]).asciiLowercased
        switch name {
        case "url", "image-set", "-webkit-image-set",
            "conic-gradient", "repeating-conic-gradient",
            "-webkit-linear-gradient", "-webkit-repeating-linear-gradient",
            "-webkit-radial-gradient", "-webkit-repeating-radial-gradient",
            "-webkit-gradient",
            "image", "cross-fade":
            return normalizedBackgroundImage(token)
        case "linear-gradient", "repeating-linear-gradient",
            "radial-gradient", "repeating-radial-gradient":
            let body = String(token[token.index(after: open)..<token.index(before: token.endIndex)])
            guard splitTopLevel(body, separator: ",").count >= 2 else { return nil }
            return normalizedBackgroundImage(token)
        default:
            return nil
        }
    }

    /// Canonical specified serialization (omits default `margin-box` when paired with a basic shape).
    package var text: String {
        switch shape {
        case .box: return reference.rawValue
        case .image(let image): return image
        default:
            let shapeText = CSSClipPath(shapeOutside: self).text
            return reference == .marginBox ? shapeText : "\(shapeText) \(reference.rawValue)"
        }
    }

    /// Computed value with absolute lengths.
    func computed(_ context: CSSInterpolationContext) -> String {
        switch shape {
        case .box: return reference.rawValue
        case .image(let image): return image
        default:
            let shapeText = CSSClipPath(shapeOutside: self).computed(context)
            return reference == .marginBox ? shapeText : "\(shapeText) \(reference.rawValue)"
        }
    }
}
