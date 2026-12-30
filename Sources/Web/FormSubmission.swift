import DOM
import Foundation
import Networking

/// HTML §4.10.22. Snapshot the form before queuing a navigation. A direct
/// submit() has no submit button, validation step or cancelable submit event.
struct FormSubmission: Sendable {
    enum Method: String {
        case get, post, dialog

        init(_ attribute: String?) {
            self = Method(rawValue: attribute?.asciiLowercased ?? "") ?? .get
        }
    }

    enum Enctype: String {
        case urlEncoded = "application/x-www-form-urlencoded"
        case plain = "text/plain"
        case multipart = "multipart/form-data"

        init(_ attribute: String?) {
            self = Enctype(rawValue: attribute?.asciiLowercased ?? "") ?? .urlEncoded
        }
    }

    let url: URL
    let target: String
    let post: FormPost?

    init?(form: Node, documentURL: URL, baseURL: URL, entries: [FormEntry]? = nil, submitter: Node? = nil) {
        let button = submitter?.isFormSubmitter == true ? submitter : nil
        let method = Method(button?["formmethod"] ?? form["method"])
        guard method != .dialog else { return nil }
        let action = button?["formaction"] ?? form["action"] ?? ""
        if documentURL.isGopherAddress || documentURL.isGeminiAddress, method == .get,
            let answer = Self.answer(
                to: action.isEmpty ? documentURL : URL(string: action, relativeTo: baseURL)?.absoluteURL,
                with: entries ?? Self.entries(of: form, submitter: submitter)
            )
        {
            url = answer
            post = nil
            target = form.navigationTarget(button?["formtarget"])
            return
        }
        guard
            var address = URLRecord.parse(
                action.isEmpty ? documentURL.absoluteString : action,
                base: URLRecord.parse(baseURL.absoluteString)
            ),
            ["http:", "https:"].contains(address.get(.protocol))
                || (method == .get && address.get(.protocol) == "data:")
        else { return nil }

        let encoding = Self.encoding(for: form)
        let entries = entries ?? Self.entries(of: form, submitter: submitter)
        if method == .post {
            post = Self.body(
                entries,
                type: Enctype(button?["formenctype"] ?? form["enctype"]),
                encoding: encoding
            )
        } else {
            address.query = Self.urlEncoded(entries, encoding: encoding)
            post = nil
        }
        guard let url = URL(string: address.href) else { return nil }
        self.url = url
        target = form.navigationTarget(button?["formtarget"])
    }

    /// A Gopher search and a Gemini prompt take one string, without field names.
    private static func answer(to action: URL?, with entries: [FormEntry]) -> URL? {
        guard let action else { return nil }
        let text = entries.map(\.value).filter { !$0.isEmpty }.joined(separator: " ")
        if action.isGeminiAddress { return action.answering(with: text) }
        guard let server = GopherAddress(action), server.isSearch else { return nil }
        return server.searching(for: text)?.url
    }

    static func encoding(for form: Node) -> WebTextEncoding {
        if let labels = form["accept-charset"] {
            for label in labels.split(whereSeparator: { " \t\n\r\u{C}".contains($0) }) {
                if let encoding = WebTextEncoding(label: String(label)) { return encoding.output }
            }
        }
        return WebTextEncoding.document(form.ownerDocument).output
    }

    static func entries(of form: Node, submitter: Node? = nil) -> [FormEntry] {
        var entries: [FormEntry] = []
        for field in form.allFormControls {
            guard !field.isDisabledFormControl,
                !field.elementAncestors.contains(where: { $0.namespace == .html && $0.tag == "datalist" })
            else { continue }
            let name = field["name"] ?? ""
            if field.isFormAssociatedCustomElement {
                if let value = field.customElementState?.formValue as? SubmittedValue {
                    entries += value.entries(named: name)
                }
                continue
            }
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
            entries.append(
                FormEntry(name, isCharsetField ? encoding(for: form).documentName : field.controlValue)
            )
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

    private static func urlEncoded(_ entries: [FormEntry], encoding: WebTextEncoding) -> String {
        let query = URLQuery()
        query.pairs = entries.map(\.normalizedPair)
        return query.serialized(using: encoding)
    }

    private static func body(_ entries: [FormEntry], type: Enctype, encoding: WebTextEncoding) -> FormPost {
        var data = Data()
        switch type {
        case .urlEncoded:
            data = Data(urlEncoded(entries, encoding: encoding).utf8)
        case .plain:
            for item in entries {
                let entry = item.normalizedPair
                data.append(contentsOf: encoding.encode("\(entry.name)=\(entry.value)\r\n") { "&#\($0);" })
            }
        case .multipart: return FormDataCodec.multipart(entries)
        }
        return FormPost(data: data, contentType: type.rawValue)
    }
}

extension Node {
    /// HTML §4.2.3, get an element's target. Links and forms share the document's default.
    func navigationTarget(_ override: String? = nil) -> String {
        let target =
            override ?? self["target"] ?? ownerDocument?.descendants.first {
                $0.namespace == .html && $0.tag == "base" && $0["target"] != nil
            }?["target"] ?? ""
        let dangling =
            target.unicodeScalars.contains("<") && target.utf8.contains { $0 == 9 || $0 == 10 || $0 == 13 }
        return dangling ? "_blank" : target
    }
}
