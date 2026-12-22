import AppKit

/// The elements assistive technology meets directly below an element, in its order.
func children(of element: NSObject) -> [NSObject] {
    let all = (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []
    return NSAccessibility.unignoredChildren(from: all).compactMap { $0 as? NSObject }
}

/// The same elements, as assistive technology questions them.
func elements(of element: NSObject) -> [any NSAccessibilityProtocol] {
    children(of: element).compactMap { $0 as? NSAccessibilityProtocol }
}
