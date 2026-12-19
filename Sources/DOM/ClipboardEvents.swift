import Foundation

package enum ClipboardAction: Sendable {
    case copy
    case cut
    case paste(String)
    case pasteRich([DataTransfer.Entry])

    package var pasteText: String? {
        switch self {
        case .paste(let text): text
        case .pasteRich(let entries):
            entries.first(where: {
                if case .string(let type, _) = $0 { return type == "text/plain" }
                return false
            }).flatMap {
                if case .string(_, let value) = $0 { return value }
                return nil
            }
        case .copy, .cut: nil
        }
    }
}

/// An HTML drag/clipboard data store supporting string and file items.
package final class DataTransfer {
    package struct FileItem: Sendable, Equatable {
        package let name: String
        package let type: String
        package let data: Data

        package init(name: String, type: String, data: Data) {
            self.name = name
            self.type = type
            self.data = data
        }
    }

    package enum Entry: Sendable, Equatable {
        case string(type: String, value: String)
        case file(FileItem)
    }
    private typealias Item = (type: String, value: String)
    private var items: [Item] = []
    private var writable = true
    package private(set) var revision = 0

    package init() {}

    fileprivate init(paste text: String) {
        items = [("text/plain", text)]
        writable = false
    }

    fileprivate init(pasteRich entries: [Entry]) {
        items = entries.compactMap { entry in
            if case .string(let type, let value) = entry { return (type, value) }
            return nil
        }
        writable = false
    }

    package var types: [String] { items.map(\.type) }
    package var entries: [(type: String, value: String)] { items }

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

    package func setData(_ value: String, for format: String) {
        guard writable else { return }
        let type = Self.format(format).type
        let previous = items.firstIndex { $0.type == type }
        if let previous { items.remove(at: previous) }
        items.append((type, value))
        revision += 1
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
    /// Only cancellation lets a copy or cut handler replace the default data.
    /// Returns all MIME entries written to `clipboardData` when canceled.
    package func dispatchClipboardItems(_ action: ClipboardAction) throws(DOMEventError)
        -> (allowed: Bool, items: [(type: String, value: String)])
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
        case .pasteRich(let entries):
            type = "paste"
            store = DataTransfer(pasteRich: entries)
        }
        defer { store.disconnect() }
        let event = DOMEvent(type: type, bubbles: true, cancelable: true)
        event.composed = true
        event.clipboardData = store
        let allowed = try dispatchEvent(event)
        return (allowed, !allowed && type != "paste" ? store.entries : [])
    }

    /// Only cancellation lets a copy or cut handler replace the default text.
    /// The optional result distinguishes an explicit empty string from no write.
    package func dispatchClipboardEvent(_ action: ClipboardAction) throws(DOMEventError)
        -> (allowed: Bool, text: String?)
    {
        let result = try dispatchClipboardItems(action)
        let text = result.items.first(where: { $0.type == "text/plain" })?.value
        return (result.allowed, text)
    }
}
