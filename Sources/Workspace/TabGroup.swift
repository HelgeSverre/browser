/// The colour of a tab group's label and line.
///
/// Declared here rather than shared with the UI kit, because no shell library may import another.
public enum GroupColor: String, Codable, CaseIterable, Sendable {
    case blue, orange, green, purple, pink, teal
}

/// Where a tab opened from a grouped tab goes.
public enum NewTabPlacement: String, Codable, Sendable {
    /// Right after the opening tab, in its group.
    case sameGroup
    /// At the end of the strip, outside every group.
    case endOfStrip
}

/// A named, coloured run of tabs that can be collapsed to its label.
public struct TabGroup: Identifiable, Codable, Sendable, Equatable {
    public let id: GroupID
    public var name: String
    public var color: GroupColor
    /// Whether the strip shows only the group's label, hiding its tabs.
    public var isCollapsed: Bool

    public init(id: GroupID = GroupID(), name: String, color: GroupColor, isCollapsed: Bool = false) {
        self.id = id
        self.name = name
        self.color = color
        self.isCollapsed = isCollapsed
    }

    /// Decodes leniently: a missing name or state takes its default and an unknown colour reads as
    /// blue, so one odd field in a saved session does not discard the whole window.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(GroupID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        color = (try? container.decodeIfPresent(GroupColor.self, forKey: .color)) ?? .blue
        isCollapsed = try container.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, isCollapsed
    }
}
