import AppKit

/// A sheet with the user's own rules, one on each line.
@MainActor
enum FilterEditor {
    static func present(_ rules: String, in window: NSWindow, answer: @escaping @MainActor (String?) -> Void)
    {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 420, height: 220)
        scroll.borderType = .bezelBorder
        guard let text = scroll.documentView as? NSTextView else { return }
        text.string = rules
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.setAccessibilityLabel("My filters")
        let alert = NSAlert()
        alert.messageText = "My filters"
        alert.informativeText = """
            One rule on each line, written as in EasyList. For example, ||ads.example^ blocks a server and \
            example.com##.banner hides an element.
            """
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        // Return makes a new line in the text.
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.first?.keyEquivalentModifierMask = .command
        alert.window.initialFirstResponder = text
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn ? text.string : nil) }
    }
}
