import AppKit

/// What a `PermissionPrompt` shows. One model describes every kind of prompt: a part that is empty
/// is left out.
public struct PermissionPromptModel {
    public typealias Tone = StatusTone

    /// A choice of device, such as which camera.
    public struct Device {
        public var label: String
        public var options: [String]
        public var selected: Int
        /// Shows the camera preview under the selector.
        public var showsPreview: Bool
        /// Shows the input level under the selector.
        public var showsLevel: Bool
        public var identifier: String

        public init(
            label: String,
            options: [String],
            selected: Int,
            showsPreview: Bool,
            showsLevel: Bool,
            identifier: String
        ) {
            self.label = label
            self.options = options
            self.selected = selected
            self.showsPreview = showsPreview
            self.showsLevel = showsLevel
            self.identifier = identifier
        }
    }

    /// Something the site can see, such as a shared window.
    public struct Source {
        public var title: String
        public var detail: String

        public init(title: String, detail: String) {
            self.title = title
            self.detail = detail
        }
    }

    /// Something the prompt states and the user cannot change in it, such as which sound a site gets.
    public struct Fact {
        public var icon: Icon
        public var label: String
        public var value: String
        public var identifier: String

        public init(icon: Icon, label: String, value: String, identifier: String) {
            self.icon = icon
            self.label = label
            self.value = value
            self.identifier = identifier
        }
    }

    /// One row of the radio list.
    public struct Choice {
        public var title: String
        public var detail: String

        public init(title: String, detail: String) {
            self.title = title
            self.detail = detail
        }
    }

    /// The site's answer for one kind of request.
    public struct Permission {
        public var icon: Icon
        public var label: String
        public var options: [String]
        public var selected: Int
        public var identifier: String

        public init(icon: Icon, label: String, options: [String], selected: Int, identifier: String) {
            self.icon = icon
            self.label = label
            self.options = options
            self.selected = selected
            self.identifier = identifier
        }
    }

    /// A button.
    public struct Action {
        public var title: String
        public var kind: Button.Kind
        public var identifier: String

        public init(title: String, kind: Button.Kind, identifier: String) {
            self.title = title
            self.kind = kind
            self.identifier = identifier
        }
    }

    public var icon: Icon
    public var tone: Tone
    public var title: String
    /// Wrapped paragraphs under the title.
    public var details: [String]
    /// Selectors, each with the preview and the level meter it asks for under it.
    public var devices: [Device]
    /// Rows with a thumbnail tile, such as the shared window.
    public var sources: [Source]
    /// The rows of the radio list, such as the sound outputs.
    public var choices: [Choice]
    public var selectedChoice: Int
    /// The heading above `facts`.
    public var factsTitle: String
    /// Rows that each state one thing, under the sources.
    public var facts: [Fact]
    /// Buttons as wide as the prompt, one under the other, such as "Stop Camera and Microphone".
    public var middleActions: [Action]
    /// The heading above `permissions`.
    public var permissionsTitle: String
    /// The site's answers, each with a selector.
    public var permissions: [Permission]
    /// The checkbox that keeps the answer for the site.
    public var remember: (title: String, detail: String)?
    /// Whether the checkbox starts checked.
    public var isRemembering: Bool
    /// The buttons at the trailing edge, in order.
    public var actions: [Action]
    /// The width of the prompt: 344, or 368 with device selectors.
    public var width: CGFloat

    public init(icon: Icon, tone: Tone, title: String) {
        self.icon = icon
        self.tone = tone
        self.title = title
        details = []
        devices = []
        sources = []
        choices = []
        selectedChoice = 0
        factsTitle = ""
        facts = []
        middleActions = []
        permissionsTitle = ""
        permissions = []
        remember = nil
        isRemembering = false
        actions = []
        width = PermissionPromptStyle.width
    }
}
