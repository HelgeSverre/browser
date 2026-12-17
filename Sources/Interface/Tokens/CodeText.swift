import AppKit

/// Code and the text of a message log: the system's monospaced face at 12 points on an 18 point line.
public enum CodeText {
    public static let size: CGFloat = 12
    public static let lineHeight: CGFloat = 18
    public static var font: NSFont { NSFont.monospacedSystemFont(ofSize: size, weight: .regular) }

    /// How far a line's text is raised so that it sits in the middle of the line.
    public static var baselineOffset: CGFloat { baselineOffset(of: font) }

    static func baselineOffset(of font: NSFont) -> CGFloat {
        let natural = font.ascender - font.descender + font.leading
        return ((lineHeight - natural) / 2).rounded(.down)
    }

    /// The attributes of code in a colour, wrapped at words and inside a word too long for a line.
    /// Another face of the same line height can replace the code face, as for a value in a list.
    public static func attributes(ink: RGBA, font: NSFont = CodeText.font) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return [
            .font: font,
            .foregroundColor: ink.nsColor,
            .paragraphStyle: paragraph,
            .baselineOffset: baselineOffset(of: font),
        ]
    }
}
