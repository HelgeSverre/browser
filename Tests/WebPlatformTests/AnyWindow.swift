import Foundation

extension Manifest {
    /// WPT's AnyHtmlHandler serves a classic script in a generated window page.
    /// Only the window URL is a test here. Worker URLs need their own runner.
    struct AnyWindow {
        let path: String
        let page: Data

        init(source: String, variants: inout any UnkeyedDecodingContainer) throws {
            let stem = String(source.dropLast(3))
            path = stem + ".html"
            var expected = Set([
                path, stem + ".worker.html", stem + ".sharedworker.html", stem + ".serviceworker.html",
            ])
            var metadata: [[String]]?
            while !variants.isAtEnd {
                var item = try variants.nestedUnkeyedContainer()
                let url = "/" + (try item.decode(String.self))
                let fields = try item.decode([String: [[String]]].self)
                let values = fields["script_metadata"] ?? []
                guard item.isAtEnd, expected.remove(url) != nil,
                    fields.keys.allSatisfy({ $0 == "script_metadata" }),
                    metadata == nil || metadata == values
                else { throw InvalidManifest("Unsupported variant for \(source)") }
                metadata = values
                if url != path { print("WPT omitted worker variant \(url)") }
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
    }
}
