import DOM
import Foundation
import HTML
import Networking
import UniformTypeIdentifiers

/// Documents for folders and files on this Mac and on FTP/SFTP servers. Names become text nodes and
/// attributes, so nothing in them can create an element.
enum FileServerDocument {
    /// The document for a directory or a text, or nil for a file that names its own type.
    static func content(for response: Response, at address: FileServerAddress) -> Node? {
        switch response.mimeType {
        case FileListing.mediaType: FileListing(body: response.data).map { directory($0, at: address) }
        case "text/plain": GopherDocument.text(response.data)
        default: nil
        }
    }

    /// The temporary HTML document for a local directory listing or unsupported binary file until the
    /// native folder view replaces it.
    static func localContent(for response: Response) -> Node? {
        switch response.mimeType {
        case FileListing.mediaType:
            FileListing(body: response.data).map { localDirectory($0, at: response.url) }
        case "application/octet-stream":
            unsupportedFile(for: response)
        default:
            nil
        }
    }

    private static func directory(_ listing: FileListing, at address: FileServerAddress) -> Node {
        makeDirectoryDocument(
            title: "Index of " + address.host + name(address.directory),
            parent: address.parent,
            listing: listing,
            entryURL: { address.url(of: $0) }
        )
    }

    private static func localDirectory(_ listing: FileListing, at url: URL) -> Node {
        let canonical = LocalFileListing.canonicalDirectoryURL(for: url)
        let displayPath = canonical.path(percentEncoded: false)
        let parent: URL? =
            displayPath == "/"
            ? nil
            : LocalFileListing.canonicalDirectoryURL(for: canonical.deletingLastPathComponent())
        return makeDirectoryDocument(
            title: "Index of " + displayPath,
            parent: parent,
            listing: listing,
            entryURL: { LocalFileListing.entryURL(for: $0, in: canonical) }
        )
    }

    private static func unsupportedFile(for response: Response) -> Node {
        let fileName = response.url.lastPathComponent
        let ext = response.url.pathExtension
        let kindDescription =
            ext.isEmpty
            ? "Binary file"
            : (UTType(filenameExtension: ext)?.localizedDescription ?? "\(ext.uppercased()) file")
        let sizeText = Int64(response.data.count).formatted(.byteCount(style: .file))
        let document = NavigatedDocument.generatedDocument(
            "<h1></h1><p data-file-kind></p><p data-file-size></p>"
                + "<button type=\"button\" data-action=\"open-external\">Open in another app</button>",
            style: PackageResources.file_server_css,
            titled: fileName
        )
        document.documentCharset = WebTextEncoding.utf8.documentName
        document.descendants.first { $0.tag == "h1" }?.append(Node(tag: "#text", data: fileName))
        document.descendants.first { $0["data-file-kind"] != nil }?.append(
            Node(tag: "#text", data: kindDescription)
        )
        document.descendants.first { $0["data-file-size"] != nil }?.append(
            Node(tag: "#text", data: sizeText)
        )
        return document
    }

    private static func makeDirectoryDocument(
        title: String,
        parent: URL?,
        listing: FileListing,
        entryURL: (FileListing.Entry) -> URL?
    ) -> Node {
        let document = NavigatedDocument.generatedDocument(
            "<h1></h1><table><thead><tr><th>Name<th>Size<th>Changed</thead><tbody></tbody></table>",
            style: PackageResources.file_server_css,
            titled: title
        )
        document.documentCharset = WebTextEncoding.utf8.documentName
        document.descendants.first { $0.tag == "h1" }?.append(Node(tag: "#text", data: title))
        guard let rows = document.descendants.first(where: { $0.tag == "tbody" }) else { return document }
        if let parent { rows.append(row("Parent directory", parent)) }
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
                    entryURL(entry),
                    entry.size.map { $0.formatted(.byteCount(style: .file)) } ?? "",
                    entry.modified?.text ?? ""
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
