import AppKit
import Interface
import Profile
import Workspace

/// One tab group of the window, as the start page offers it.
struct StartPageGroup: Equatable {
    let id: GroupID
    let name: String
    let color: GroupColor
    let count: Int
    let firstTab: TabID?

    /// A group without a name is called after its colour, as the strip's menus call it.
    var title: String { name.isEmpty ? "\(color.rawValue.capitalized) Group" : name }

    /// The strip's groups in strip order.
    static func all(in strip: TabStrip) -> [StartPageGroup] {
        strip.runs.compactMap { run in
            guard case .group(let group, let members) = run else { return nil }
            return StartPageGroup(
                id: group.id,
                name: group.name,
                color: group.color,
                count: members.count,
                firstTab: members.first
            )
        }
    }
}
