import DOM
import Foundation
import HTML
import Networking

/// Documents for what FTP and SFTP servers send. Names become text nodes and attributes, so nothing in them
/// can create an element.
enum FileServerDocument {
    /// The document for a directory or a text, or nil for a file that names its own type.
    static func content(for response: Response, at address: FileServerAddress) -> Node? {
        switch response.mimeType {
        case FileListing.mediaType: FileListing(body: response.data).map { directory($0, at: address) }
        case "text/plain": GopherDocument.text(response.data)
        default: nil
        }
    }

    private static func directory(_ listing: FileListing, at address: FileServerAddress) -> Node {
        let title = "Index of " + address.host + name(address.directory)
        let document = NavigatedDocument.generatedDocument(
            "<h1></h1><table><thead><tr><th>Name<th>Size<th>Changed</thead><tbody></tbody></table>",
            style: """
                h1 { font-size: 1.25em }
                th, td { padding: 2px 24px 2px 0; text-align: left }
                th:nth-child(2), td:nth-child(2) { text-align: right }
                """,
            titled: title
        )
        document.documentCharset = WebTextEncoding.utf8.documentName
        document.descendants.first { $0.tag == "h1" }?.append(Node(tag: "#text", data: title))
        guard let rows = document.descendants.first(where: { $0.tag == "tbody" }) else { return document }
        if let parent = address.parent { rows.append(row("Parent directory", parent)) }
        // Directories come first. Names sort as the Finder sorts them.
        let entries = listing.entries.map { (entry: $0, name: name($0.name)) }.sorted {
            let (first, second) = ($0.entry.kind == .directory, $1.entry.kind == .directory)
            guard first == second else { return first }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        for (entry, name) in entries {
            rows.append(
                row(
                    entry.kind == .directory ? name + "/" : name,
                    address.url(of: entry),
                    entry.size.map { $0.formatted(.byteCount(style: .file)) } ?? "",
                    entry.modified ?? ""
                )
            )
        }
        return document
    }

    private static func row(_ name: String, _ url: URL?, _ details: String...) -> Node {
        let row = Node(tag: "tr")
        let link = Node(tag: "a", attributes: url.map { ["href": $0.absoluteString] } ?? [:])
        link.append(Node(tag: "#text", data: name))
        let cell = Node(tag: "td")
        cell.append(link)
        row.append(cell)
        for detail in details {
            let cell = Node(tag: "td")
            cell.append(Node(tag: "#text", data: detail))
            row.append(cell)
        }
        return row
    }

    private static func name(_ bytes: Data) -> String {
        GopherDocument.encoding(of: bytes).decode(bytes)
    }
}
