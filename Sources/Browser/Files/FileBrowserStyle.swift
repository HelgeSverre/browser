import AppKit
import Interface

/// Visual tokens and dimensions for the native folder view, derived from `Theme`
/// to match the approved light and dark designs.
struct FileBrowserStyle: Equatable, Sendable {
    static let headerHeight: CGFloat = 48
    static let footerHeight: CGFloat = 44
    static let columnHeaderHeight: CGFloat = 28
    static let rowHeight: CGFloat = 28
    static let detailsWidth: CGFloat = 300
    static let searchWidth: CGFloat = 240
    static let searchMinimumWidth: CGFloat = 120
    static let searchHeight: CGFloat = 28
    static let chipHeight: CGFloat = 22
    static let crumbHeight: CGFloat = 28
    static let actionButtonHeight: CGFloat = 28
    static let previewHeight: CGFloat = 148

    let page: RGBA
    let tile: RGBA
    let field: RGBA
    let surface: RGBA
    let hover: RGBA
    let border: RGBA
    let text: RGBA
    let text2: RGBA
    let text3: RGBA
    let accent: RGBA
    let onAccent: RGBA
    let danger: RGBA
    let onDanger: RGBA
    let green: RGBA
    let folder: RGBA
    let selection: RGBA
    let warn: RGBA
    let warnInk: RGBA
    let warnBg: RGBA
    let warnRing: RGBA
    let secondaryButtonBg: RGBA
    let secondaryButtonBorder: RGBA

    init(_ theme: Theme) {
        let p = theme.palette
        page = p.page
        tile = p.tile
        field = p.field
        surface = p.surface
        hover = p.hover
        border = p.border
        text = p.text
        text2 = p.text2
        text3 = p.text3
        accent = p.accent
        onAccent = p.onAccent
        danger = p.danger
        onDanger = p.onDanger
        green = p.string
        folder = p.keyword
        switch theme.scheme {
        case .dark:
            selection = RGBA(0x26304F)
            warn = RGBA(0xF2A65A)
            warnInk = RGBA(0xF5BB80)
            warnBg = RGBA(0x231D17)
            warnRing = RGBA(0x4A3826)
            secondaryButtonBg = RGBA(0x3A3D45)
            secondaryButtonBorder = RGBA(0x4A4E57)
        case .light:
            selection = RGBA(0xDCE4FB)
            warn = RGBA(0xB4530A)
            warnInk = RGBA(0x6E3104)
            warnBg = RGBA(0xFBF1E8)
            warnRing = RGBA(0xE9CDB4)
            secondaryButtonBg = p.surface
            secondaryButtonBorder = p.border
        }
    }
}
