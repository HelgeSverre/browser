import Foundation

package enum ClipboardAction: Sendable {
    case copy
    case cut
    case paste(String)
}

/// The string portion of an HTML drag data store. An event can share it with
/// script without granting access to anything outside the current operation.
package final class DataTransfer {
    private typealias Item = (type: String, value: String)
    private var items: [Item] = []
    private var writable = true
    package private(set) var revision = 0

    package init() {}

    fileprivate init(paste text: String) {
        items = [("text/plain", text)]
        writable = false
    }

    package var types: [String] { items.map(\.type) }

    private static func format(_ name: String) -> (type: String, firstURL: Bool) {
        let name = name.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\u{c}")).asciiLowercased
        switch name {
        case "text": return ("text/plain", false)
        case "url": return ("text/uri-list", true)
        default:
            let essence = name.prefix { $0 != ";" }
            if essence == "text/plain" || essence == "text/uri-list" {
                return (String(essence), false)
            }
            return (name, false)
        }
    }

    package func data(for format: String) -> String? {
        let (type, firstURL) = Self.format(format)
        guard let item = items.first(where: { $0.type == type }) else { return nil }
        guard firstURL else { return item.value }
        // The legacy URL alias requests the first non-comment URI in the list.
        var first: String?
        item.value.enumerateLines { line, stop in
            guard !line.isEmpty, !line.hasPrefix("#") else { return }
            first = line
            stop = true
        }
        return first
    }

    /// Replace in list order only after checking capacity. A read-only or
    /// disconnected store ignores writes and never needs additional space.
    package func setData(_ value: String, for format: String, byteLimit: Int) -> Bool {
        guard writable else { return true }
        let type = Self.format(format).type
        let previous = items.firstIndex { $0.type == type }
        guard previous != nil || items.count < 256 else { return false }
        var available = byteLimit
        for item in items where item.type != type {
            available -= item.type.utf8.count + item.value.utf8.count
        }
        guard type.utf8.count <= available, value.utf8.count <= available - type.utf8.count else {
            return false
        }
        if let previous { items.remove(at: previous) }
        items.append((type, value))
        revision += 1
        return true
    }

    package func clearData(_ format: String?) {
        guard writable, !items.isEmpty else { return }
        if let format {
            let type = Self.format(format).type
            guard let index = items.firstIndex(where: { $0.type == type }) else { return }
            items.remove(at: index)
        } else {
            items.removeAll()
        }
        revision += 1
    }

    fileprivate func disconnect() {
        writable = false
        items.removeAll()
        revision += 1
    }
}

extension Node {
    /// Only cancellation lets a copy or cut handler replace the default text.
    /// The optional result distinguishes an explicit empty string from no write.
    package func dispatchClipboardEvent(_ action: ClipboardAction) throws(DOMEventError)
        -> (allowed: Bool, text: String?)
    {
        let type: String
        let store: DataTransfer
        switch action {
        case .copy:
            type = "copy"
            store = DataTransfer()
        case .cut:
            type = "cut"
            store = DataTransfer()
        case .paste(let text):
            type = "paste"
            store = DataTransfer(paste: text)
        }
        defer { store.disconnect() }
        let event = DOMEvent(type: type, bubbles: true, cancelable: true)
        event.composed = true
        event.clipboardData = store
        let allowed = try dispatchEvent(event)
        return (allowed, !allowed && type != "paste" ? store.data(for: "text/plain") : nil)
    }
}
