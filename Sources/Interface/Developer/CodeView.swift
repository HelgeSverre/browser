import AppKit

/// One line of a `CodeView`, in coloured runs. The text is shown exactly as given.
public struct CodeLine: Hashable, Sendable {
    public var runs: [LogRun]

    public init(_ runs: [LogRun]) { self.runs = runs }
    public init(_ text: String) { runs = [LogRun(text)] }

    public var text: String { runs.map(\.text).joined() }
}

public struct CodeViewAppearance: Hashable, Sendable {
    public let ink, number: RGBA
}

public enum CodeViewStyle {
    public static let paddingX = Space.x14
    public static let paddingY = Space.x8
    /// Space between a line's number and its text.
    public static let gap = Space.x12
    /// The least room the numbers take, which fits two digits.
    public static let minimumNumberWidth: CGFloat = 16

    public static func resolve(_ theme: Theme) -> CodeViewAppearance {
        CodeViewAppearance(ink: theme.palette.text, number: theme.palette.text3)
    }

    /// The room the numbers of `count` lines take: that of the longest number in the code face.
    public static func numberWidth(forLines count: Int) -> CGFloat {
        let widest = NSAttributedString(string: "\(max(count, 1))", attributes: [.font: CodeText.font])
        return max(minimumNumberWidth, ceil(widest.size().width))
    }
}

/// Lines of code, each with its number before it. A line too long for the view wraps under itself.
/// To assistive technology it is one text; the numbers are decoration.
public final class CodeView: KitView, HeightForWidth {
    public var lines: [CodeLine] {
        didSet { if lines != oldValue { rebuild() } }
    }

    /// The name of the text, read by assistive technology.
    public var label: String

    private var rows: [(number: Label, text: RunsLabel)] = []
    private var measured: (width: CGFloat, heights: [CGFloat])?

    public init(_ lines: [CodeLine] = [], label: String) {
        self.lines = lines
        self.label = label
        super.init(frame: .zero)
        rebuild()
    }

    public override var isFlipped: Bool { true }

    private func rebuild() {
        while rows.count > lines.count {
            let row = rows.removeLast()
            row.number.removeFromSuperview()
            row.text.removeFromSuperview()
        }
        while rows.count < lines.count {
            let number = Label("\(rows.count + 1)", style: .label)
            number.fontOverride = CodeText.font
            number.takesPointer = false
            number.setAccessibilityElement(false)
            let text = RunsLabel()
            addSubview(number)
            addSubview(text)
            rows.append((number, text))
        }
        write()
        measured = nil
        (superview as? ScrollPane)?.contentChanged()
        needsLayout = true
        needsDisplay = true
    }

    private func write() {
        let theme = interfaceTheme
        let appearance = CodeViewStyle.resolve(theme)
        for (row, line) in zip(rows, lines) {
            row.number.ink = appearance.number
            let string = NSMutableAttributedString()
            for run in line.runs {
                let ink = LogListStyle.ink(of: run.tone, in: appearance.ink, theme)
                string.append(NSAttributedString(string: run.text, attributes: CodeText.attributes(ink: ink)))
            }
            row.text.attributedStringValue = string
        }
    }

    private func textWidth(in width: CGFloat) -> CGFloat {
        let style = CodeViewStyle.self
        return max(0, width - 2 * style.paddingX - style.numberWidth(forLines: lines.count) - style.gap)
    }

    private func heights(forWidth width: CGFloat) -> [CGFloat] {
        if let measured, measured.width == width { return measured.heights }
        let available = textWidth(in: width)
        let heights = rows.map { $0.text.height(forTextWidth: available) }
        measured = (width, heights)
        return heights
    }

    public func height(forWidth width: CGFloat) -> CGFloat {
        2 * CodeViewStyle.paddingY + heights(forWidth: width).reduce(0, +)
    }

    /// Where a line's text is shown in the view's coordinates. Lines count from zero.
    public func frame(ofLine index: Int) -> NSRect? {
        layoutSubtreeIfNeeded()
        return rows.indices.contains(index) ? rows[index].text.frame.insetBy(dx: Label.inset, dy: 0) : nil
    }

    public override func layout() {
        super.layout()
        let style = CodeViewStyle.self
        let numberWidth = style.numberWidth(forLines: lines.count)
        let textX = style.paddingX + numberWidth + style.gap
        let available = textWidth(in: bounds.width)
        var y = style.paddingY
        for (row, height) in zip(rows, heights(forWidth: bounds.width)) {
            let size = row.number.fittingSize
            // The number ends where the room for numbers ends, on the line's first row.
            row.number.frame = NSRect(
                x: style.paddingX + numberWidth - row.number.textWidth - Label.inset,
                y: y + ((CodeText.lineHeight - size.height) / 2).rounded(.down),
                width: size.width,
                height: size.height
            )
            row.text.frame = NSRect(
                x: textX - Label.inset,
                y: y,
                width: available + 2 * Label.inset,
                height: height
            )
            y += height
        }
    }

    public override func refresh() { write() }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { lines.map(\.text).joined(separator: "\n") }
    public override func accessibilityChildren() -> [Any]? { [] }
}
