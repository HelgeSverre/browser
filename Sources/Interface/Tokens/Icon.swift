import CoreGraphics

/// The kit's line icons. Each is drawn in a 24-unit box with the y axis pointing down, and stroked.
public enum Icon: CaseIterable, Sendable {
    case back, forward, reload, download, sidebar, more
    case search, globe, star, close, plus, check, chevronRight, chevronDown
    case folder, audio, muted, appearance, tabs, bookmark, shield, history, sliders
    case terminal, errorMark, warningMark, infoMark, chevronLeft, clear, filter, dockSide, dockBottom
    case camera, microphone, screen, bell, location, speaker, cameraOff, microphoneOff, clipboard
    case screenOff
    case file, fileText, fileImage, fileArchive, fileCode, fileTable, link, server, mac, lock
    case upload, moveFolder, rename, trash, undo, stop, questionMark, chevronUp
    case splitSide, splitStacked, grip, swap

    /// The side of the box the paths are drawn in.
    public static let box: CGFloat = 24

    /// Stroke width in box units.
    public var lineWidth: CGFloat {
        switch self {
        case .close, .chevronRight, .chevronDown, .chevronLeft, .chevronUp, .errorMark, .warningMark,
            .infoMark, .questionMark:
            2
        case .check, .more: 3
        case .grip: 2.5
        default: 1.75
        }
    }

    /// The glyph's outline in box units, y down.
    public var path: CGPath {
        switch self {
        case .back: PathData.path("M15 5l-7 7 7 7")
        case .forward: PathData.path("M9 5l7 7-7 7")
        case .reload: PathData.path("M20 12a8 8 0 1 1-2.3-5.6M20 4v5h-5")
        case .download: PathData.path("M12 4v11M7 11l5 5 5-5M5 20h14")
        case .sidebar: PathData.path("M4 5h16v14H4zM9 5v14")
        case .more: PathData.path("M5 12h.01M12 12h.01M19 12h.01")
        case .search: PathData.path("M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14zM20 20l-4-4")
        case .globe:
            PathData.path("M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 3c5 5 5 13 0 18-5-5-5-13 0-18zM3 12h18")
        case .star:
            PathData.path("M12 4l2.5 5.2 5.7.8-4.1 4 1 5.6L12 17l-5.1 2.6 1-5.6-4.1-4 5.7-.8z")
        case .close: PathData.path("M6 6l12 12M18 6L6 18")
        case .plus: PathData.path("M12 5v14M5 12h14")
        case .check: PathData.path("M5 12l5 5 9-10")
        case .chevronRight: PathData.path("M9 6l6 6-6 6")
        case .chevronDown: PathData.path("M6 9l6 6 6-6")
        case .folder:
            PathData.path("M3 7a1 1 0 0 1 1-1h5l2 2h9a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z")
        case .audio: PathData.path("M4 10v4h3l5 4V6L7 10zM16 9a4 4 0 0 1 0 6")
        case .muted: PathData.path("M4 10v4h3l5 4V6L7 10zM16 10l4 4M20 10l-4 4")
        case .appearance:
            PathData.path(
                "M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8zM12 2v2M12 20v2M2 12h2M20 12h2"
                    + "M5 5l1.5 1.5M17.5 17.5L19 19M19 5l-1.5 1.5M6.5 17.5L5 19"
            )
        case .tabs: PathData.path("M4 9h16v10H4zM4 9V5h7v4")
        case .bookmark: PathData.path("M7 4h10v16l-5-4-5 4z")
        case .shield: PathData.path("M12 3l8 3v6c0 4.5-3.2 7.9-8 9-4.8-1.1-8-4.5-8-9V6z")
        case .history: PathData.path("M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 7v5l3 2")
        case .sliders: PathData.path("M4 7h10M18 7h2M4 17h4M12 17h8M14 5v4M8 15v4")
        case .terminal: PathData.path("M4 5h16v14H4zM8 10l3 2.5L8 15M13 15h3")
        case .errorMark: PathData.path("M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM9 9l6 6M15 9l-6 6")
        case .warningMark: PathData.path("M12 4l9 16H3l9-16zM12 10v4M12 17v.5")
        case .infoMark: PathData.path("M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 11v6M12 7.5v.5")
        case .chevronLeft: PathData.path("M15 6l-6 6 6 6")
        case .clear: PathData.path("M12 4a8 8 0 1 0 0 16 8 8 0 0 0 0-16zM6.5 6.5l11 11")
        case .filter: PathData.path("M4 6h16M7 12h10M10 18h4")
        case .dockSide: PathData.path("M4 5h16v14H4zM14 5v14")
        case .dockBottom: PathData.path("M4 5h16v14H4zM4 14h16")
        case .camera: PathData.path(Self.cameraData)
        case .microphone: PathData.path(Self.microphoneData)
        case .screen: PathData.path(Self.screenData)
        case .screenOff: PathData.path(Self.screenData + Self.slashData)
        case .bell: PathData.path("M6 16v-5a6 6 0 0 1 12 0v5l1.5 2h-15zM10 20a2 2 0 0 0 4 0")
        // The design's smooth curve, written as the plain curve it stands for.
        case .location:
            PathData.path(
                "M12 21c0 0-6-5.6-6-10a6 6 0 0 1 12 0c0 4.4-6 10-6 10zM12 9a2 2 0 1 0 0 4 2 2 0 0 0 0-4z"
            )
        case .speaker: PathData.path("M4 9h4l5-4v14l-5-4H4zM16 9a4 4 0 0 1 0 6M18.5 6.5a8 8 0 0 1 0 11")
        case .clipboard: PathData.path("M8 5h8v3H8zM8 6H6v14h12V6h-2")
        case .cameraOff: PathData.path(Self.cameraData + Self.slashData)
        case .microphoneOff: PathData.path(Self.microphoneData + Self.slashData)
        case .file: PathData.path("M6 3h8l4 4v14H6zM14 3v4h4")
        case .fileText: PathData.path("M6 3h8l4 4v14H6zM14 3v4h4M9 12h6M9 16h6")
        case .fileImage: PathData.path("M4 5h16v14H4zM4 16l5-5 4 4 2-2 5 5M15 9h.01")
        case .fileArchive: PathData.path("M4 4h16v5H4zM5 9v11h14V9M10 13h4")
        case .fileCode: PathData.path("M9 8l-4 4 4 4M15 8l4 4-4 4")
        case .fileTable: PathData.path("M4 5h16v14H4zM4 10h16M10 5v14")
        case .link:
            PathData.path(
                "M10 14a4 4 0 0 0 6 0l3-3a4 4 0 0 0-6-6l-1 1M14 10a4 4 0 0 0-6 0l-3 3a4 4 0 0 0 6 6l1-1"
            )
        case .server: PathData.path("M4 4h16v7H4zM4 13h16v7H4zM8 7.5h.01M8 16.5h.01")
        case .mac: PathData.path("M4 5h16v11H4zM2 20h20")
        case .lock: PathData.path("M6 11h12v9H6zM8 11V8a4 4 0 0 1 8 0v3")
        case .upload: PathData.path("M12 16V5M7 9l5-5 5 5M5 20h14")
        case .moveFolder:
            PathData.path(
                "M3 7a1 1 0 0 1 1-1h5l2 2h9a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1zM9 13h6M12.5 10.5L15 13l-2.5 2.5"
            )
        case .rename: PathData.path("M4 20l1-4L16 5l3 3L8 19zM14 7l3 3")
        case .trash: PathData.path("M5 7h14M10 7V4h4v3M7 7l1 13h8l1-13")
        case .undo: PathData.path("M9 7L4 12l5 5M4 12h10a5 5 0 0 1 0 10h-2")
        case .stop: PathData.path("M7 7h10v10H7z")
        case .questionMark: PathData.path("M9 9a3 3 0 1 1 4 3c-1 .5-1 1-1 2M12 18v.5")
        case .chevronUp: PathData.path("M7 14l5-5 5 5")
        case .splitSide: PathData.path("M4 5h16v14H4zM12 5v14")
        case .splitStacked: PathData.path("M4 5h16v14H4zM4 12h16")
        case .grip: PathData.path("M9 7h.01M15 7h.01M9 12h.01M15 12h.01M9 17h.01M15 17h.01")
        case .swap: PathData.path("M7 8h12l-3-3M17 16H5l3 3")
        }
    }

    private static let cameraData = "M3 7h11v10H3zM14 10.5l7-3.5v10l-7-3.5"
    private static let microphoneData =
        "M12 3a3 3 0 0 0-3 3v5a3 3 0 0 0 6 0V6a3 3 0 0 0-3-3zM6 11a6 6 0 0 0 12 0M12 17v4"
    /// The stroke across a device that is turned off or blocked.
    private static let screenData = "M3 5h18v11H3zM8 20h8M12 16v4"
    private static let slashData = "M4 4l16 16"

    /// The outline scaled to a square of `side` points for a layer whose y axis points up.
    public func path(side: CGFloat) -> CGPath {
        let scale = side / Self.box
        var flip = CGAffineTransform(translationX: 0, y: side).scaledBy(x: scale, y: -scale)
        return path.copy(using: &flip) ?? path
    }
}

/// Builds a path from the subset of SVG path data the kit's icons use: M, L, H, V, C, A and Z in both cases.
enum PathData {
    static func path(_ data: String) -> CGPath {
        var scanner = Scanner(data)
        let path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var command: Character = "M"
        while let next = scanner.command(after: command) {
            command = next
            let relative = next.isLowercase
            func point() -> CGPoint? {
                guard let x = scanner.number(), let y = scanner.number() else { return nil }
                return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            }
            switch next.uppercased() {
            case "M":
                guard let target = point() else { return path }
                path.move(to: target)
                current = target
                start = target
                // Further coordinate pairs after a move are lines.
                command = relative ? "l" : "L"
            case "L":
                guard let target = point() else { return path }
                path.addLine(to: target)
                current = target
            case "H":
                guard let x = scanner.number() else { return path }
                current.x = relative ? current.x + x : x
                path.addLine(to: current)
            case "V":
                guard let y = scanner.number() else { return path }
                current.y = relative ? current.y + y : y
                path.addLine(to: current)
            case "C":
                guard let first = point(), let second = point(), let target = point() else { return path }
                path.addCurve(to: target, control1: first, control2: second)
                current = target
            case "A":
                guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                    let large = scanner.flag(), let sweep = scanner.flag(), let target = point()
                else { return path }
                addArc(
                    to: path,
                    from: current,
                    to: target,
                    radii: CGSize(width: abs(rx), height: abs(ry)),
                    rotation: rotation * .pi / 180,
                    large: large,
                    sweep: sweep
                )
                current = target
            case "Z":
                path.closeSubpath()
                current = start
            default:
                return path
            }
        }
        return path
    }

    /// Adds an SVG elliptical arc, converting its end points to a centre and angles (SVG 2, appendix B.2.4).
    private static func addArc(
        to path: CGMutablePath,
        from: CGPoint,
        to: CGPoint,
        radii: CGSize,
        rotation: CGFloat,
        large: Bool,
        sweep: Bool
    ) {
        guard radii.width > 0, radii.height > 0, from != to else {
            path.addLine(to: to)
            return
        }
        var rx = radii.width
        var ry = radii.height
        let cosine = cos(rotation)
        let sine = sin(rotation)
        let dx = (from.x - to.x) / 2
        let dy = (from.y - to.y) / 2
        let x = cosine * dx + sine * dy
        let y = -sine * dx + cosine * dy
        let excess = x * x / (rx * rx) + y * y / (ry * ry)
        if excess > 1 {
            rx *= excess.squareRoot()
            ry *= excess.squareRoot()
        }
        let numerator = rx * rx * ry * ry - rx * rx * y * y - ry * ry * x * x
        let denominator = rx * rx * y * y + ry * ry * x * x
        let factor = (large != sweep ? 1 : -1) * max(0, numerator / denominator).squareRoot()
        let centerX = factor * rx * y / ry
        let centerY = factor * -ry * x / rx
        let center = CGPoint(
            x: cosine * centerX - sine * centerY + (from.x + to.x) / 2,
            y: sine * centerX + cosine * centerY + (from.y + to.y) / 2
        )
        let startAngle = atan2((y - centerY) / ry, (x - centerX) / rx)
        var delta = atan2((-y - centerY) / ry, (-x - centerX) / rx) - startAngle
        if sweep, delta < 0 { delta += 2 * .pi }
        if !sweep, delta > 0 { delta -= 2 * .pi }
        let transform = CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: rotation)
            .scaledBy(x: rx, y: ry)
        path.addRelativeArc(
            center: .zero,
            radius: 1,
            startAngle: startAngle,
            delta: delta,
            transform: transform
        )
    }

    private struct Scanner {
        private let characters: [Character]
        private var index = 0

        init(_ text: String) { characters = Array(text) }

        private mutating func skipSeparators() {
            while index < characters.count, characters[index] == " " || characters[index] == "," {
                index += 1
            }
        }

        /// The next command letter, or the previous command when more numbers follow it.
        mutating func command(after previous: Character) -> Character? {
            skipSeparators()
            guard index < characters.count else { return nil }
            if characters[index].isLetter {
                index += 1
                return characters[index - 1]
            }
            return previous.uppercased() == "Z" ? nil : previous
        }

        mutating func number() -> CGFloat? {
            skipSeparators()
            var text = ""
            var seenPoint = false
            while index < characters.count {
                let character = characters[index]
                if character.isNumber {
                    text.append(character)
                } else if character == ".", !seenPoint {
                    seenPoint = true
                    text.append(character)
                } else if character == "-" || character == "+", text.isEmpty {
                    text.append(character)
                } else {
                    break
                }
                index += 1
            }
            return Double(text).map { CGFloat($0) }
        }

        /// An arc flag: one digit, which may touch the number after it.
        mutating func flag() -> Bool? {
            skipSeparators()
            guard index < characters.count, characters[index] == "0" || characters[index] == "1" else {
                return nil
            }
            index += 1
            return characters[index - 1] == "1"
        }
    }
}
