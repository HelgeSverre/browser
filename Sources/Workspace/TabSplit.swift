/// Two tabs that share one place in a strip and show their pages next to each other.
///
/// ``TabStrip`` owns every split and keeps its members adjacent, unpinned and in one group. A
/// split is changed only through the strip.
public struct TabSplit: Codable, Sendable, Equatable {
    /// How the two pages share the page area.
    public enum Axis: String, Codable, Sendable {
        /// Left and right of a vertical divider.
        case sideBySide
        /// Above and below a horizontal divider.
        case stacked
    }

    /// The share of the page area the first page may be given. A view may narrow this further to
    /// keep both panes usable.
    public static let fractions = 0.1...0.9

    /// The left or top page.
    public internal(set) var first: TabID
    /// The right or bottom page.
    public internal(set) var second: TabID
    public internal(set) var axis: Axis
    /// The first page's preferred share of the page area, inside ``fractions``.
    public internal(set) var fraction: Double
    /// The member that was selected last. Selecting the split's place in the strip selects it.
    public internal(set) var active: TabID

    init(first: TabID, second: TabID, axis: Axis, fraction: Double = 0.5, active: TabID? = nil) {
        self.first = first
        self.second = second
        self.axis = axis
        self.fraction = Self.fitted(fraction)
        self.active = active == second ? second : first
    }

    /// Decodes leniently: an unknown axis reads as side by side, a missing or unusable share as
    /// equal halves and a last active tab that is not a member as the first one. The strip checks
    /// the members themselves.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        first = try container.decode(TabID.self, forKey: .first)
        second = try container.decode(TabID.self, forKey: .second)
        axis = (try? container.decodeIfPresent(Axis.self, forKey: .axis)) ?? .sideBySide
        fraction = Self.fitted((try? container.decodeIfPresent(Double.self, forKey: .fraction)) ?? 0.5)
        active = (try? container.decodeIfPresent(TabID.self, forKey: .active)) == second ? second : first
    }

    private enum CodingKeys: String, CodingKey {
        case first, second, axis, fraction, active
    }

    /// Both members, the left or top one first.
    public var members: [TabID] { [first, second] }

    public func contains(_ id: TabID) -> Bool { first == id || second == id }

    /// The other member, or nil when `id` is not a member.
    public func partner(of id: TabID) -> TabID? {
        id == first ? second : id == second ? first : nil
    }

    /// A share inside ``fractions``. A value that is not a number gives equal halves.
    static func fitted(_ fraction: Double) -> Double {
        guard fraction.isFinite else { return 0.5 }
        return min(max(fraction, fractions.lowerBound), fractions.upperBound)
    }
}
