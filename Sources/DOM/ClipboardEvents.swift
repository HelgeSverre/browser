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

    package enum Mode: Sendable, Equatable {
        case readWrite
        case readOnly
        case protected
    }

    private struct Item {
        let id: Int
        let entry: Entry
    }

    private var items: [Item] = []
    private var nextItemID = 1
    package private(set) var mode: Mode = .readWrite
    package private(set) var revision = 0
    package var dropEffect = "none"
    package var effectAllowed = "uninitialized"

    package init() {}

    package init(dragFiles files: [FileItem]) {
        mode = .protected
        for file in files { append(.file(file)) }
    }

    fileprivate init(paste text: String) {
        mode = .readOnly
        append(.string(type: "text/plain", value: text))
    }

    fileprivate init(pasteRich entries: [Entry]) {
        mode = .readOnly
        var seenStringTypes = Set<String>()
        for entry in entries {
            switch entry {
            case .string(let type, let value):
                let normalized = Self.format(type).type
                guard seenStringTypes.insert(normalized).inserted else { continue }
                append(.string(type: normalized, value: value))
            case .file(let file):
                append(.file(file))
            }
        }
    }

    private func append(_ entry: Entry) {
        items.append(Item(id: nextItemID, entry: entry))
        nextItemID += 1
    }

    package var types: [String] {
        var result: [String] = []
        var hasFiles = false
        for item in items {
            switch item.entry {
            case .string(let type, _): result.append(type)
            case .file: hasFiles = true
            }
        }
        if hasFiles { result.append("Files") }
        return result
    }

    package var entries: [(type: String, value: String)] {
        guard mode != .protected else { return [] }
        return items.compactMap { item in
            if case .string(let type, let value) = item.entry { return (type, value) }
            return nil
        }
    }

    package var itemEntries: [Entry] {
        guard mode != .protected else { return [] }
        return items.map(\.entry)
    }

    package var files: [FileItem] {
        guard mode != .protected else { return [] }
        return items.compactMap { item in
            if case .file(let file) = item.entry { return file }
            return nil
        }
    }

    package var itemCount: Int {
        guard mode != .protected else { return 0 }
        return items.count
    }

    package func itemID(at index: Int) -> Int? {
        guard mode != .protected, items.indices.contains(index) else { return nil }
        return items[index].id
    }

    package func entry(forItemID id: Int) -> Entry? {
        guard mode != .protected else { return nil }
        return items.first(where: { $0.id == id })?.entry
    }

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
        guard mode != .protected else { return nil }
        let (type, firstURL) = Self.format(format)
        guard
            let value = items.lazy.compactMap({ item -> String? in
                if case .string(let entryType, let entryValue) = item.entry, entryType == type {
                    return entryValue
                }
                return nil
            }).first
        else { return nil }
        guard firstURL else { return value }
        // The legacy URL alias requests the first non-comment URI in the list.
        var first: String?
        value.enumerateLines { line, stop in
            guard !line.isEmpty, !line.hasPrefix("#") else { return }
            first = line
            stop = true
        }
        return first
    }

    package func setData(_ value: String, for format: String) {
        guard mode == .readWrite else { return }
        let type = Self.format(format).type
        let previous = items.firstIndex {
            if case .string(let entryType, _) = $0.entry { return entryType == type }
            return false
        }
        if let previous { items.remove(at: previous) }
        append(.string(type: type, value: value))
        revision += 1
    }

    package func clearData(_ format: String?) {
        guard mode == .readWrite, !items.isEmpty else { return }
        if let format {
            let type = Self.format(format).type
            guard
                let index = items.firstIndex(where: {
                    if case .string(let entryType, _) = $0.entry { return entryType == type }
                    return false
                })
            else { return }
            items.remove(at: index)
            revision += 1
        } else {
            let before = items.count
            items.removeAll {
                if case .string = $0.entry { return true }
                return false
            }
            if items.count != before { revision += 1 }
        }
    }

    /// Adds a string item when writable. Returns `false` only when a string
    /// item with the normalized MIME type already exists (caller throws `NotSupportedError`).
    package func addString(_ value: String, type: String) -> Bool {
        guard mode == .readWrite else { return true }
        let normalized = type.asciiLowercased
        let exists = items.contains {
            if case .string(let entryType, _) = $0.entry { return entryType == normalized }
            return false
        }
        guard !exists else { return false }
        append(.string(type: normalized, value: value))
        revision += 1
        return true
    }

    /// Adds a file item when writable, returning the inserted index or `nil` if not writable.
    package func addFile(_ file: FileItem) -> Int? {
        guard mode == .readWrite else { return nil }
        let index = items.count
        append(.file(file))
        revision += 1
        return index
    }

    /// Removes the item at `index` when writable. Returns `false` if mode is not read/write.
    package func removeItem(at index: Int) -> Bool {
        guard mode == .readWrite else { return false }
        if items.indices.contains(index) {
            items.remove(at: index)
            revision += 1
        }
        return true
    }

    package func clearItems() {
        guard mode == .readWrite, !items.isEmpty else { return }
        items.removeAll()
        revision += 1
    }

    package func setMode(_ next: Mode) {
        guard mode != next else { return }
        mode = next
        revision += 1
    }

    package func replaceFiles(_ files: [FileItem]) {
        items.removeAll {
            if case .file = $0.entry { return true }
            return false
        }
        for file in files { append(.file(file)) }
        revision += 1
    }

    package func disconnect() {
        mode = .protected
        items.removeAll()
        revision += 1
    }
}

extension Node {
    /// Only cancellation lets a copy or cut handler replace the default data.
    /// Returns all entries (string and file) written to `clipboardData` when canceled.
    package func dispatchClipboardTransfer(_ action: ClipboardAction) throws(DOMEventError)
        -> (allowed: Bool, entries: [DataTransfer.Entry])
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
        return (allowed, !allowed && type != "paste" ? store.itemEntries : [])
    }

    /// Only cancellation lets a copy or cut handler replace the default data.
    /// Returns all MIME entries written to `clipboardData` when canceled.
    package func dispatchClipboardItems(_ action: ClipboardAction) throws(DOMEventError)
        -> (allowed: Bool, items: [(type: String, value: String)])
    {
        let result = try dispatchClipboardTransfer(action)
        let strings: [(type: String, value: String)] = result.entries.compactMap { entry in
            if case .string(let type, let value) = entry { return (type, value) }
            return nil
        }
        return (result.allowed, strings)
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
