import DOM
import Foundation
import HTML
import Profile
import Web

/// Reads the Netscape bookmark file, the HTML export format that browsers share.
///
/// Pure and not bound to an actor, so a caller can read and parse the file in a background task.
enum BookmarkImport {
    enum Failure: Error, Equatable, Sendable, LocalizedError {
        /// The file is larger than `limit` bytes. The parser holds the whole text in memory several times
        /// over, so a large file is refused before reading it as text.
        case tooLarge(limit: Int)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let limit):
                "The file is larger than \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file))."
            }
        }
    }

    /// 20 MB, counted as the Finder counts file sizes.
    static let maximumSize = 20_000_000

    /// The folders and links of an exported bookmark file, in file order.
    ///
    /// The text is UTF-8, or Windows-1252 when it is not valid UTF-8. The parsed document is walked in
    /// document order, so the result does not depend on where the parser placed the unclosed `DT` and `P`
    /// elements of the format:
    /// - An `H3` starts a folder titled with its text. The next `DL` in document order holds its contents.
    ///   A `PERSONAL_TOOLBAR_FOLDER` attribute marks the exporting browser's bookmarks bar.
    /// - A `DL` with no folder waiting for it adds its contents to the enclosing folder.
    /// - An `A` with an `http` or `https` `HREF` is a link. Other links are dropped.
    ///
    /// Titles are trimmed and runs of whitespace become one space.
    static func parse(_ data: Data, limit: Int = maximumSize) throws -> [ImportedBookmark] {
        guard data.count <= limit else { throw Failure.tooLarge(limit: limit) }
        let source =
            String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
            ?? String(decoding: data, as: UTF8.self)
        var level = Level()
        level.visit(HTMLParser.parse(source, scriptingEnabled: false).children)
        return level.items
    }

    /// The contents of one folder, collected as its part of the document is walked.
    private struct Level {
        private(set) var items: [ImportedBookmark] = []
        /// The index of the folder whose heading was read and whose list has not been reached yet.
        private var awaitingList: Int?

        mutating func visit(_ nodes: [Node]) {
            for node in nodes {
                switch node.tag {
                case "a":
                    if let href = node["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                        let url = URL(string: href), url.isWebAddress
                    {
                        items.append(ImportedBookmark(title: title(of: node), url: url))
                    }
                case "h3":
                    let bar = node["personal_toolbar_folder"].map { $0.lowercased() != "false" } ?? false
                    items.append(ImportedBookmark(title: title(of: node), isBar: bar))
                    awaitingList = items.count - 1
                case "dl":
                    if let folder = awaitingList {
                        awaitingList = nil
                        var contents = Level()
                        contents.visit(node.children)
                        items[folder].children = contents.items
                    } else {
                        visit(node.children)
                    }
                default:
                    visit(node.children)
                }
            }
        }

        /// Splits on scalars because a CR LF pair is a single `Character`.
        private func title(of node: Node) -> String {
            node.textContent.unicodeScalars
                .split { " \t\n\r\u{c}".unicodeScalars.contains($0) }
                .map(String.init)
                .joined(separator: " ")
        }
    }
}
