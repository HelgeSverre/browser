import AppKit
import Interface
import Testing

@testable import Browser

/// What automation sees of one element.
struct Seen: Equatable, CustomStringConvertible {
    var identifier: String
    var role: NSAccessibility.Role?
    var label: String

    var description: String { "\(identifier) \(role?.rawValue ?? "-") \"\(label)\"" }
}

/// The accessibility tree as automation and assistive technology walk it.
extension ViewportTests {
    /// The elements assistive technology meets directly below `element`, in its order. The system
    /// serves the children an element lists as they are: a view listed there is met even when it is
    /// not an accessibility element, as a part without a role or a name.
    func children(of element: NSObject) -> [NSObject] {
        let all = (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []
        return all.compactMap { $0 as? NSObject }
    }

    /// Every element below `element`, depth first, as automation walks the tree.
    func descendants(of element: NSObject) -> [NSObject] {
        children(of: element).flatMap { [$0] + descendants(of: $0) }
    }

    /// The regions automation meets at the top of a window's content view, in reading order.
    func regions(in content: NSView) -> [NSObject] {
        NSAccessibility.unignoredChildren(from: [content]).compactMap { $0 as? NSObject }
    }

    /// What automation sees of `element`.
    func seen(_ element: NSObject) -> Seen {
        let item = element as? NSAccessibilityProtocol
        return Seen(
            identifier: identifier(element),
            role: item?.accessibilityRole(),
            label: item?.accessibilityLabel() ?? ""
        )
    }

    /// The identifier automation finds an element by, empty for none.
    func identifier(_ element: NSObject?) -> String {
        (element as? NSAccessibilityProtocol)?.accessibilityIdentifier() ?? ""
    }

    /// The identifiers of `elements`, in their order.
    func identifiers(_ elements: [NSObject]) -> [String] { elements.map(identifier) }

    /// The kit menu that opens once a request from assistive technology has returned.
    func openedMenu() async throws -> PopupMenu {
        for _ in 0..<10 where KitMenu.shown == nil { await Task.yield() }
        return try #require(KitMenu.shown)
    }
}
