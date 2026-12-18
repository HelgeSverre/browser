import DOM
import Foundation
import Networking

extension Node {
    var formMethod: FormSubmission.Method {
        FormSubmission.Method(rawValue: self["method"]?.asciiLowercased ?? "") ?? .get
    }

    var formEnctype: FormSubmission.Enctype {
        FormSubmission.Enctype(rawValue: self["enctype"]?.asciiLowercased ?? "") ?? .urlEncoded
    }
}

/// HTML §4.10.22. Snapshot the form before queuing a navigation. A direct
/// submit() has no submit button, validation step or cancelable submit event.
struct FormSubmission: Sendable {
    enum Method: String { case get, post, dialog }

    enum Enctype: String {
        case urlEncoded = "application/x-www-form-urlencoded"
        case plain = "text/plain"
        case multipart = "multipart/form-data"
    }

    let url: URL
    let target: String
    let post: FormPost?

    init?(form: Node, documentURL: URL, baseURL: URL) {
        let method = form.formMethod
        guard method != .dialog else { return nil }
        let action = form["action"] ?? ""
        guard
            var address = URLRecord.parse(
                action.isEmpty ? documentURL.absoluteString : action,
                base: URLRecord.parse(baseURL.absoluteString)
            ), ["http:", "https:"].contains(address.get(.protocol))
        else { return nil }

        let entries = Self.entries(of: form)
        if method == .post {
            post = Self.body(entries, type: form.formEnctype)
        } else {
            address.query = Self.urlEncoded(entries)
            post = nil
        }
        guard let url = URL(string: address.href) else { return nil }
        self.url = url
        let target =
            form["target"] ?? form.ownerDocument?.descendants.first {
                $0.namespace == .html && $0.tag == "base" && $0["target"] != nil
            }?["target"] ?? ""
        self.target =
            target.unicodeScalars.contains("<") && target.utf8.contains { $0 == 9 || $0 == 10 || $0 == 13 }
            ? "_blank" : target
    }

    private struct Entry {
        let name: String
        let value: String
        let emptyFile: Bool

        init(_ name: String, _ value: String, emptyFile: Bool = false) {
            self.name = Self.normalize(name)
            self.value = Self.normalize(value)
            self.emptyFile = emptyFile
        }

        private static func normalize(_ text: String) -> String {
            guard text.utf8.contains(13) || text.utf8.contains(10) else { return text }
            return text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
        }
    }

    private static func entries(of form: Node) -> [Entry] {
        var entries: [Entry] = []
        for field in form.formControls {
            guard let name = field["name"], !name.isEmpty, !field.isDisabledFormControl,
                !field.elementAncestors.contains(where: { $0.namespace == .html && $0.tag == "datalist" })
            else { continue }
            switch field.tag {
            case "select":
                for option in field.options where option.optionSelected && !option.optionDisabled {
                    entries.append(Entry(name, option.optionValue))
                }
                continue
            case "input":
                switch field.inputType {
                case "button", "reset", "submit": continue
                case "checkbox", "radio":
                    guard field.inputChecked else { continue }
                case "file":
                    // File controls currently expose only an empty selection.
                    entries.append(Entry(name, "", emptyFile: true))
                    continue
                default: break
                }
            case "textarea": break
            default: continue
            }
            let isCharsetField =
                field.tag == "input" && field.inputType == "hidden" && name.asciiLowercased == "_charset_"
            entries.append(Entry(name, isCharsetField ? "UTF-8" : field.controlValue))
            if let dirname = field["dirname"], !dirname.isEmpty,
                field.tag == "textarea"
                    || ["hidden", "text", "search", "tel", "url", "email", "password"].contains(
                        field.inputType
                    )
            {
                entries.append(Entry(dirname, direction(of: field)))
            }
        }
        return entries
    }

    private static func direction(of field: Node) -> String {
        for element in field.elementAncestors where element.namespace == .html {
            switch element["dir"]?.asciiLowercased {
            case "ltr": return "ltr"
            case "rtl": return "rtl"
            case "auto":
                let text = element === field ? field.controlValue : element.textContent
                if text.isEmpty { continue }
                // The first strong bidirectional character decides the direction.
                let rtl = #"^[^\p{bc=L}]*[\p{bc=R}\p{bc=AL}]"#
                return text.range(of: rtl, options: .regularExpression) == nil ? "ltr" : "rtl"
            default:
                if element === field, field.tag == "input", field.inputType == "tel" { return "ltr" }
            }
        }
        return "ltr"
    }

    private static func urlEncoded(_ entries: [Entry]) -> String {
        let query = URLQuery()
        query.pairs = entries.map { ($0.name, $0.value) }
        return query.serialized
    }

    private static func body(_ entries: [Entry], type: Enctype) -> FormPost {
        var data = Data()
        var contentType = type.rawValue
        switch type {
        case .urlEncoded:
            data = Data(urlEncoded(entries).utf8)
        case .plain:
            for entry in entries {
                data.append(contentsOf: "\(entry.name)=\(entry.value)\r\n".utf8)
            }
        case .multipart:
            let boundary = UUID().uuidString
            contentType += "; boundary=\(boundary)"
            for entry in entries {
                let name = entry.name.replacingOccurrences(of: "\r\n", with: "%0D%0A", options: .literal)
                    .replacingOccurrences(of: "\"", with: "%22", options: .literal)
                data.append(
                    contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"".utf8
                )
                if entry.emptyFile {
                    data.append(contentsOf: "; filename=\"\"\r\nContent-Type: application/octet-stream".utf8)
                }
                data.append(contentsOf: "\r\n\r\n\(entry.value)\r\n".utf8)
            }
            data.append(contentsOf: "--\(boundary)--\r\n".utf8)
        }
        return FormPost(data: data, contentType: contentType)
    }
}
