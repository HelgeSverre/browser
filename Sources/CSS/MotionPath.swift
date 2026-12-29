import CoreGraphics
import Foundation

/// CSS Motion Path 1 §2–§4 parsing, validation, and canonical serialization.
package enum CSSMotionPath {
    package static let longhands = [
        "offset-position", "offset-path", "offset-distance", "offset-rotate", "offset-anchor",
    ]

    package enum RaySize: String, Equatable, Sendable {
        case closestSide = "closest-side"
        case closestCorner = "closest-corner"
        case farthestSide = "farthest-side"
        case farthestCorner = "farthest-corner"
        case sides
    }

    package enum CoordBox: String, CaseIterable, Equatable, Sendable {
        case borderBox = "border-box"
        case paddingBox = "padding-box"
        case contentBox = "content-box"
        case marginBox = "margin-box"
        case fillBox = "fill-box"
        case strokeBox = "stroke-box"
        case viewBox = "view-box"
    }

    package enum Path: Equatable, Sendable {
        case none
        case path(SVGPathSegments)
        case url(String)
        case ray(degrees: Double, size: RaySize, contain: Bool, position: CSSPosition?)
        case shape(CSSClipPath)

        package static func parse(_ raw: String) -> Path? {
            let trimmed = raw.trimmingCSSWhitespace()
            let lower = trimmed.asciiLowercased
            if lower == "none" { return Path.none }

            let tokens = splitWhitespace(trimmed)
            guard !tokens.isEmpty else { return nil }

            if tokens.count == 1, let open = trimmed.firstIndex(of: "("),
                matchingParen(in: trimmed, from: open) == trimmed.index(before: trimmed.endIndex)
            {
                let fn = String(trimmed[..<open]).asciiLowercased
                let body = String(
                    trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]
                ).trimmingCSSWhitespace()
                switch fn {
                case "url":
                    guard let url = parseURLFunction(trimmed, from: trimmed.startIndex),
                        url.end == trimmed.endIndex
                    else { return nil }
                    return .url(url.value)
                case "path":
                    var parts = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
                        .map { $0.trimmingCSSWhitespace() }
                    if parts.count == 2 {
                        let rule = parts[0].asciiLowercased
                        guard rule == "nonzero" || rule == "evenodd" else { return nil }
                        parts.removeFirst()
                    }
                    guard parts.count == 1, let first = parts[0].first, first == "\"" || first == "'",
                        let string = quotedString(in: parts[0], from: parts[0].startIndex),
                        string.end == parts[0].endIndex,
                        let segments = SVGPathSegments(string.value)
                    else { return nil }
                    return .path(segments)
                case "ray":
                    return parseRay(body)
                default:
                    break
                }
            }

            guard let clip = CSSClipPath(trimmed), clip.reference != .halfBorder else { return nil }
            switch clip.shape {
            case .box, .inset, .ellipse, .polygon, .commands, .path:
                return .shape(clip)
            case .url:
                return nil
            }
        }

        private static func parseRay(_ body: String) -> Path? {
            let tokens = splitWhitespace(body)
            guard !tokens.isEmpty else { return nil }
            let atIndex = tokens.firstIndex { $0.asciiLowercased == "at" }
            let main = atIndex.map { Array(tokens[..<$0]) } ?? tokens
            guard !main.isEmpty else { return nil }
            var position: CSSPosition?
            if let atIndex {
                let posTokens = Array(tokens[(atIndex + 1)...])
                guard !posTokens.isEmpty, let parsed = CSSPosition(posTokens) else { return nil }
                position = parsed
            }
            var degrees: Double?
            var size: RaySize?
            var contain = false
            for token in main {
                let lower = token.asciiLowercased
                if lower == "contain" {
                    guard !contain else { return nil }
                    contain = true
                } else if let raySize = RaySize(rawValue: lower) {
                    guard size == nil else { return nil }
                    size = raySize
                } else if degrees == nil, let angle = cssRawAngle(lower) {
                    degrees = angle
                } else {
                    return nil
                }
            }
            guard let degrees else { return nil }
            return .ray(degrees: degrees, size: size ?? .closestSide, contain: contain, position: position)
        }

        package var serialized: String {
            switch self {
            case .none:
                return "none"
            case .url(let reference):
                return "url(\(serializedCSSString(reference)))"
            case .path(let segments):
                return "path(\(serializedCSSString(segments.text)))"
            case .ray(let degrees, let size, let contain, let position):
                var parts = ["\(cssOMNumber(degrees))deg"]
                if size != .closestSide { parts.append(size.rawValue) }
                if contain { parts.append("contain") }
                if let position { parts.append("at \(position.text)") }
                return "ray(\(parts.joined(separator: " ")))"
            case .shape(let clip):
                return clip.text
            }
        }
    }

    package enum Rotate: Equatable, Sendable {
        case auto(offsetDegrees: Double)
        case fixed(degrees: Double)

        package static func parse(_ raw: String) -> Rotate? {
            let tokens = splitWhitespace(raw)
            guard (1...2).contains(tokens.count) else { return nil }
            var keyword: String?
            var angle: Double?
            for token in tokens {
                let lower = token.asciiLowercased
                if lower == "auto" || lower == "reverse" {
                    guard keyword == nil else { return nil }
                    keyword = lower
                } else if angle == nil, let degrees = cssRawAngle(lower) {
                    angle = degrees
                } else {
                    return nil
                }
            }
            switch (keyword, angle) {
            case ("auto", nil):
                return .auto(offsetDegrees: 0)
            case ("reverse", nil):
                return .auto(offsetDegrees: 180)
            case ("auto", let deg?):
                return .auto(offsetDegrees: deg)
            case ("reverse", let deg?):
                return .auto(offsetDegrees: 180 + deg)
            case (nil, let deg?):
                return .fixed(degrees: deg)
            default:
                return nil
            }
        }

        package var serialized: String {
            switch self {
            case .auto(let offset):
                if offset == 0 { return "auto" }
                if offset == 180 { return "reverse" }
                return "auto \(cssOMNumber(offset))deg"
            case .fixed(let degrees):
                return "\(cssOMNumber(degrees))deg"
            }
        }
    }

    static func normalized(_ input: String, for name: String) -> String? {
        let lower = input.asciiLowercased
        switch name {
        case "offset-path":
            return Path.parse(input)?.serialized
        case "offset-distance":
            return CSSLength.accepts(input) ? input.trimmingCSSWhitespace() : nil
        case "offset-rotate":
            return Rotate.parse(input)?.serialized
        case "offset-anchor":
            if lower == "auto" { return "auto" }
            return CSSPosition(splitWhitespace(input))?.text
        case "offset-position":
            if lower == "normal" || lower == "auto" { return lower }
            return CSSPosition(splitWhitespace(input))?.text
        default:
            return nil
        }
    }

    /// CSS Motion Path 1 §2.6: `[ offset-position? [ offset-path [ offset-distance || offset-rotate ]? ]? ]! [ / offset-anchor ]?`
    static func expandShorthand(
        _ value: String,
        make: (String, String) -> Declaration
    ) -> [Declaration]? {
        let sections = splitTopLevel(value, separator: "/")
        guard !value.hasSuffix("/"), (1...2).contains(sections.count) else { return nil }
        var anchor = "auto"
        if sections.count == 2 {
            guard let parsedAnchor = normalized(sections[1], for: "offset-anchor") else { return nil }
            anchor = parsedAnchor
        }

        let tokens = splitWhitespace(sections[0])
        guard !tokens.isEmpty else { return nil }

        var position = "normal"
        var path = "none"
        var distance = "0px"
        var rotate = "auto"

        func isCoordBoxToken(_ token: String) -> Bool {
            CoordBox(rawValue: token.asciiLowercased) != nil
        }
        func isBasicShapeToken(_ token: String) -> Bool {
            let lower = token.asciiLowercased
            return lower.hasPrefix("path(") || lower.hasPrefix("shape(")
                || lower.hasPrefix("circle(") || lower.hasPrefix("ellipse(")
                || lower.hasPrefix("inset(") || lower.hasPrefix("polygon(")
                || lower.hasPrefix("rect(") || lower.hasPrefix("xywh(")
        }
        func isPathStartToken(_ token: String) -> Bool {
            let lower = token.asciiLowercased
            return lower == "none" || lower.hasPrefix("ray(") || lower.hasPrefix("url(")
                || isBasicShapeToken(token) || isCoordBoxToken(token)
        }

        let pathStart = tokens.firstIndex(where: isPathStartToken)

        if let pathStart {
            if pathStart > 0 {
                let posText = tokens[..<pathStart].joined(separator: " ")
                guard let parsedPos = normalized(posText, for: "offset-position") else { return nil }
                position = parsedPos
            }

            var pathEnd = pathStart + 1
            if pathEnd < tokens.count {
                let first = tokens[pathStart]
                let second = tokens[pathEnd]
                if (isBasicShapeToken(first) && isCoordBoxToken(second))
                    || (isCoordBoxToken(first) && isBasicShapeToken(second))
                {
                    pathEnd += 1
                }
            }

            let pathText = tokens[pathStart..<pathEnd].joined(separator: " ")
            guard let parsedPath = normalized(pathText, for: "offset-path") else { return nil }
            path = parsedPath

            var rest = Array(tokens[pathEnd...])
            if !rest.isEmpty {
                // Consume optional `<offset-distance>` and/or `<offset-rotate>` (1–2 tokens) in either order.
                var sawDistance = false
                var sawRotate = false
                var i = 0
                while i < rest.count {
                    let token = rest[i]
                    if !sawDistance, CSSLength.accepts(token), cssRawAngle(token) == nil || token == "0" {
                        distance = token
                        sawDistance = true
                        i += 1
                    } else if !sawRotate {
                        if i + 1 < rest.count,
                            let two = Rotate.parse("\(rest[i]) \(rest[i + 1])")
                        {
                            rotate = two.serialized
                            sawRotate = true
                            i += 2
                        } else if let one = Rotate.parse(token) {
                            rotate = one.serialized
                            sawRotate = true
                            i += 1
                        } else {
                            return nil
                        }
                    } else {
                        return nil
                    }
                }
                rest.removeAll()
            }
        } else {
            let posText = tokens.joined(separator: " ")
            guard let parsedPos = normalized(posText, for: "offset-position") else { return nil }
            position = parsedPos
        }

        return [
            make("offset-position", position),
            make("offset-path", path),
            make("offset-distance", distance),
            make("offset-rotate", rotate),
            make("offset-anchor", anchor),
        ]
    }
}
