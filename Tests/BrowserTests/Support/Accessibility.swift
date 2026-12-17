import AppKit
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

    func seen(_ element: NSObject) -> Seen {
        let item = element as? NSAccessibilityProtocol
        return Seen(
            identifier: item?.accessibilityIdentifier() ?? "",
            role: item?.accessibilityRole(),
            label: item?.accessibilityLabel() ?? ""
        )
    }
}
