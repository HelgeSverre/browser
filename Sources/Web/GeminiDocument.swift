import DOM
import Foundation
import Networking

/// Documents for the replies of a Gemini server. Its text becomes text nodes and attributes, so nothing
/// in it can create an element.
enum GeminiDocument {
    /// The document for a reply, or nil for a type that is shown as it is over HTTP.
    static func content(for response: Response, visit: GeminiVisit) -> Node? {
        let reply = visit.reply
        switch reply.kind {
        case .input: return prompt(reply, at: response.url)
        case .success:
            guard let document = success(response) else { return nil }
            if visit.isIncomplete { note(incomplete, in: document) }
            return document
        case .redirect:
            return notice(
                "This page moved to an address outside Gemini",
                link: reply.message,
                at: response.url
            )
        case .temporaryFailure, .permanentFailure, .certificateNeeded:
            return failure(reply, isRelayed: visit.proxy != nil, at: response.url)
        }
    }

    private static let incomplete =
        "The connection ended early. Part of this page may be missing."

    /// Where the page breaks off is where the reader notices.
    private static func note(_ text: String, in document: Node) {
        let note = element("p", text, attributes: ["role": "note"])
        document.descendants.first { $0.tag == "body" }?.append(note)
    }

    private static func success(_ response: Response) -> Node? {
        let type = response.mimeType ?? ""
        if type.hasPrefix("image/"), type != "image/svg+xml" {
            return NavigatedDocument.imageDocument(response)
        }
        guard type.hasPrefix("text/"), type != "text/html", type != "text/xml" else { return nil }
        let text = WebTextEncoding.decode(response.data, charset: response.charset)
        let document =
            type == "text/gemini"
            ? gemtext(text, language: language(of: response), at: response.url)
            : NavigatedDocument.textDocument(text)
        let encoding = WebTextEncoding.bom(response.data) ?? response.charset.flatMap(WebTextEncoding.init)
        document.documentCharset = (encoding ?? .utf8).documentName
        return document
    }

    private static func language(of response: Response) -> String? {
        MediaType.extract(from: response.headerValues(for: "Content-Type"))?.language
    }

    private static let style = """
        body { max-width: 42em; margin: 2em auto; padding: 0 1em; line-height: 1.5; \
        overflow-wrap: break-word }
        p { margin: 0; min-height: 1.5em; white-space: pre-wrap }
        ul, blockquote, pre { margin: 0.5em 0 }
        ul { list-style: none; padding-left: 1.5em }
        li::before { content: "\u{2022}"; position: absolute; margin-left: -1em }
        blockquote { padding-left: 1.5em; font-style: italic }
        pre { overflow-x: auto; line-height: 1.2 }
        """

    private static func gemtext(_ text: String, language: String?, at url: URL) -> Node {
        let blocks = Gemtext.blocks(text)
        let title = blocks.lazy.compactMap { block -> String? in
            if case .heading(_, let text) = block, !text.isEmpty { text } else { nil }
        }.first
        let document = page(titled: title ?? place(url))
        if let language {
            document.descendants.first { $0.tag == "html" }?.setAttribute("lang", value: language)
        }
        guard let body = document.descendants.first(where: { $0.tag == "body" }) else { return document }
        /// Collects adjacent items or quote lines in one list or quote.
        func container(_ tag: String) -> Node {
            if let last = body.children.last, last.tag == tag { return last }
            let node = Node(tag: tag)
            body.append(node)
            return node
        }
        for block in blocks {
            switch block {
            case .text(let text): body.append(element("p", text))
            case .link(let address, let name):
                let line = Node(tag: "p")
                line.append(element("a", name, attributes: ["href": address]))
                body.append(line)
            case .heading(let level, let text): body.append(element("h\(level)", text))
            case .item(let text): container("ul").append(element("li", text))
            case .quote(let text): container("blockquote").append(element("p", text))
            case .preformatted(let lines, let description):
                body.append(
                    element(
                        "pre",
                        lines.joined(separator: "\n"),
                        attributes: description.isEmpty ? [:] : ["aria-label": description]
                    )
                )
            }
        }
        return document
    }

    /// The form answers with the query alone. `FormSubmission` leaves out the field's name.
    private static func prompt(_ reply: GeminiReply, at url: URL) -> Node {
        let document = page(titled: place(url))
        let isSensitive = reply.status == GeminiReply.sensitiveInput
        let form = Node(tag: "form")
        let label = element("label", reply.message, attributes: ["for": "answer"])
        let line = Node(tag: "p")
        line.append(label)
        form.append(line)
        let field = Node(tag: "p")
        field.append(
            Node(
                tag: "input",
                attributes: [
                    "id": "answer", "name": "answer", "type": isSensitive ? "password" : "text",
                    "autofocus": "",
                ]
            )
        )
        field.append(Node(tag: "#text", data: " "))
        field.append(element("button", "Send"))
        form.append(field)
        document.descendants.first { $0.tag == "body" }?.append(form)
        return document
    }

    private static func failure(_ reply: GeminiReply, isRelayed: Bool, at url: URL) -> Node {
        let title =
            switch reply.status {
            case 41: "The server is unavailable"
            case 43: "The server could not reach another server"
            case 44: "The server asks you to slow down"
            case 51: "This page was not found"
            case 52: "This page is gone"
            case 53: "The server does not serve this address"
            case 59: "The server did not understand the request"
            case 60...69 where isRelayed: "This page asks who you are, which does not work through a proxy"
            case 61: "Your identity may not open this page"
            case 62: "The server does not accept your identity"
            case 60...69: "This page asks who you are"
            case 50...59: "The server cannot show this page"
            default: "The server cannot show this page right now"
            }
        let document = notice(title, detail: reply.message, at: url)
        if reply.kind == .certificateNeeded, !isRelayed {
            note("Reload the page to choose an identity.", in: document)
        }
        return document
    }

    private static func notice(_ title: String, detail: String = "", link: String? = nil, at url: URL) -> Node
    {
        let document = page(titled: title)
        let body = document.descendants.first { $0.tag == "body" }
        body?.append(element("h1", title))
        if !detail.isEmpty { body?.append(element("p", detail)) }
        let line = Node(tag: "p")
        if let link {
            line.append(element("a", link, attributes: ["href": link]))
        } else {
            line.append(Node(tag: "#text", data: url.absoluteString))
        }
        body?.append(line)
        return document
    }

    private static func page(titled title: String) -> Node {
        let document = NavigatedDocument.generatedDocument("", style: style, titled: title)
        document.documentCharset = WebTextEncoding.utf8.documentName
        return document
    }

    private static func place(_ url: URL) -> String {
        (url.host(percentEncoded: false) ?? "") + url.path(percentEncoded: false)
    }

    private static func element(_ tag: String, _ text: String, attributes: [String: String] = [:]) -> Node {
        let node = Node(tag: tag, attributes: attributes)
        if !text.isEmpty { node.append(Node(tag: "#text", data: text)) }
        return node
    }
}
