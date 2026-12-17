import AppKit
import Interface
import Profile
import Workspace

/// How the tab strip behaves, as the user set it.
struct TabStripPreferences: Equatable {
    /// Whether a group shows its name beside its tabs. Without it the group is only underlined.
    var showsGroupLabels = true
    /// Whether a tab opened from a grouped tab joins that group. Otherwise it goes to the end of
    /// the strip, outside every group.
    var newTabOpensInSameGroup = true
    /// Whether tabs that do not fit at their narrowest drop to their leading marks.
    var compactTabs = false

    var placement: NewTabPlacement { newTabOpensInSameGroup ? .sameGroup : .endOfStrip }
}

extension TabStripPreferences {
    /// The strip's share of the user's settings.
    init(_ settings: Profile.Settings) {
        self.init(
            showsGroupLabels: settings.showsGroupLabels,
            newTabOpensInSameGroup: settings.newTabOpensInSameGroup,
            compactTabs: settings.compactTabs
        )
    }
}
