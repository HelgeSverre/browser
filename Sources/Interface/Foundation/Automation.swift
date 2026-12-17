import AppKit

extension NSView {
    /// A stable name by which automation finds this view in the accessibility tree. It is AppKit's
    /// accessibility identifier, so `setAccessibilityIdentifier` does the same.
    ///
    /// Every kit component keeps the identifier it is given. A component whose accessibility element
    /// is an inner view, such as `TextField`, passes it on to that view. Parts built from data carry
    /// their own: `ListRow.identifier` and `TreeNode.identifier`. Parts built from a fixed set take the
    /// owner's identifier with a suffix: a segment is `<owner>.<index>`, a swatch `<owner>.<hue>`, and
    /// a dropdown's list and options are `<owner>.list` and `<owner>.option.<index>`. A `PopupMenu`
    /// names its panel, its list `<name>.list`, and the menu opened from an item `<item>.menu`.
    public var automationIdentifier: String? {
        get {
            let identifier = accessibilityIdentifier()
            return identifier.isEmpty ? nil : identifier
        }
        set { setAccessibilityIdentifier(newValue) }
    }

    /// The identifier of a part of this view, or nil when the view has none.
    func automationIdentifier(suffix: String) -> String? {
        automationIdentifier.map { "\($0).\(suffix)" }
    }
}
