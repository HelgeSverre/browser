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

    init?(form: Node, documentURL: URL, baseURL: URL, entries: [FormEntry]? = nil) {
        let method = form.formMethod
        guard method != .dialog else { return nil }
        let action = form["action"] ?? ""
        guard
            var address = URLRecord.parse(
                action.isEmpty ? documentURL.absoluteString : action,
                base: URLRecord.parse(baseURL.absoluteString)
            ), ["http:", "https:"].contains(address.get(.protocol))
        else { return nil }

        let entries = entries ?? Self.entries(of: form)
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

    static func entries(of form: Node, submitter: Node? = nil) -> [FormEntry] {
        var entries: [FormEntry] = []
        for field in form.allFormControls {
            guard !field.isDisabledFormControl,
                !field.elementAncestors.contains(where: { $0.namespace == .html && $0.tag == "datalist" })
            else { continue }
            let name = field["name"] ?? ""
            if field.tag == "input", field.inputType == "image" {
                guard field === submitter else { continue }
                let prefix = name.isEmpty ? "" : name + "."
                entries.append(FormEntry(prefix + "x", "0"))
                entries.append(FormEntry(prefix + "y", "0"))
                continue
            }
            guard !name.isEmpty else { continue }
            switch field.tag {
            case "button":
                if field === submitter { entries.append(FormEntry(name, field["value"] ?? "")) }
                continue
            case "select":
                for option in field.options where option.optionSelected && !option.optionDisabled {
                    entries.append(FormEntry(name, option.optionValue))
                }
                continue
            case "input":
                switch field.inputType {
                case "button", "reset": continue
                case "submit" where field !== submitter: continue
                case "checkbox", "radio":
                    guard field.inputChecked else { continue }
                case "file":
                    // File controls currently expose only an empty selection.
                    entries.append(
                        FormEntry(
                            name,
                            file: ScriptBlob(bytes: Data(), type: "application/octet-stream", name: "")
                        )
                    )
                    continue
                default: break
                }
            case "textarea": break
            default: continue
            }
            let isCharsetField =
                field.tag == "input" && field.inputType == "hidden" && name.asciiLowercased == "_charset_"
            entries.append(FormEntry(name, isCharsetField ? "UTF-8" : field.controlValue))
            if let dirname = field["dirname"], !dirname.isEmpty,
                field.tag == "textarea"
                    || ["hidden", "text", "search", "tel", "url", "email", "password", "submit"].contains(
                        field.inputType
                    )
            {
                entries.append(FormEntry(dirname, direction(of: field)))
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

    private static func urlEncoded(_ entries: [FormEntry]) -> String {
        let query = URLQuery()
        query.pairs = entries.map(\.normalizedPair)
        return query.serialized
    }

    private static func body(_ entries: [FormEntry], type: Enctype) -> FormPost {
        var data = Data()
        switch type {
        case .urlEncoded:
            data = Data(urlEncoded(entries).utf8)
        case .plain:
            for item in entries {
                let entry = item.normalizedPair
                data.append(contentsOf: "\(entry.name)=\(entry.value)\r\n".utf8)
            }
        case .multipart: return FormDataCodec.multipart(entries)
        }
        return FormPost(data: data, contentType: type.rawValue)
    }
}
