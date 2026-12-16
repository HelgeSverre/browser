import Foundation

extension Manifest {
    /// WPT's AnyHtmlHandler serves a classic script in a generated window page.
    /// Worker and JS shell variants need their own runners.
    struct AnyWindow {
        let path: String
        let page: Data

        init(source: String, variants: inout any UnkeyedDecodingContainer) throws {
            let stem = String(source.dropLast(3))
            path = stem + ".html"
            // A null URL with jsshell: true denotes the original .any.js file.
            var expected: Set<String?> = [
                path, stem + ".worker.html", stem + ".sharedworker.html", stem + ".serviceworker.html", nil,
            ]
            var metadata: [[String]]?
            while !variants.isAtEnd {
                var item = try variants.nestedUnkeyedContainer()
                let url = try item.decodeIfPresent(String.self).map { "/" + $0 }
                var fields = try item.decode([String: Field].self)
                guard
                    case .metadata(let values) = fields.removeValue(forKey: "script_metadata")
                        ?? .metadata([]),
                    fields == (url == nil ? ["jsshell": .flag(true)] : [:]),
                    item.isAtEnd, expected.remove(url) != nil,
                    metadata == nil || metadata == values
                else { throw InvalidManifest("Unsupported variant for \(source)") }
                metadata = values
                if let url {
                    if url != path { print("WPT omitted worker variant \(url)") }
                } else {
                    print("WPT omitted JS shell variant \(source)")
                }
            }
            guard let metadata, !expected.contains(path) else { throw InvalidManifest("Missing \(path)") }

            var title = ""
            var scripts = ["/resources/testharness.js", "/resources/testharnessreport.js"]
            for pair in metadata {
                guard pair.count == 2 else { throw InvalidManifest("Invalid metadata for \(source)") }
                switch pair[0] {
                case "global" where pair[1].split(separator: ",").contains("window"):
                    break
                case "title":
                    let text = pair[1].replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                    title = "<title>\(text)</title>"
                case "script":
                    scripts.append(pair[1])
                default:
                    throw InvalidManifest("Unsupported \(pair[0]) metadata for \(source)")
                }
            }
            func tag(_ path: String) throws -> String {
                guard path.hasSuffix(".js"), !path.hasPrefix("//"),
                    path.allSatisfy({ $0.isLetter || $0.isNumber || "/._-".contains($0) })
                else { throw InvalidManifest("Unsupported script path \(path)") }
                return "<script src=\"\(path)\"></script>"
            }
            page = try Data(
                """
                <!doctype html>
                <meta charset=utf-8>
                \(title)
                <script>
                self.GLOBAL = {
                  isWindow: function() { return true; },
                  isWorker: function() { return false; },
                  isShadowRealm: function() { return false; }
                };
                </script>
                \(scripts.map(tag).joined(separator: "\n"))
                <div id=log></div>
                \(tag(source))
                """.utf8
            )
        }

        private enum Field: Decodable, Equatable {
            case metadata([[String]])
            case flag(Bool)

            init(from decoder: any Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let flag = try? value.decode(Bool.self) {
                    self = .flag(flag)
                } else {
                    self = .metadata(try value.decode([[String]].self))
                }
            }
        }
    }
}
