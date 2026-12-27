import Foundation

extension Node {
    /// HTML §7.4.6.4: the element that a fragment indicates. The literal fragment comes before its
    /// percent-decoded form. An empty fragment and `top` can indicate no element.
    package func elementIndicated(by fragment: String) -> Node? {
        guard !fragment.isEmpty else { return nil }
        func element(named name: String) -> Node? {
            elementByID(.unicode(name))
                ?? descendants.first { $0.namespace == .html && $0.tag == "a" && $0["name"] == name }
        }
        if let element = element(named: fragment) { return element }
        guard let decoded = fragment.removingPercentEncoding, decoded != fragment else { return nil }
        return element(named: decoded)
    }
}
