import Foundation

extension Manifest {
    /// Serve the classic window and dedicated worker wrappers from WPT's tools/serve/serve.py.
    struct AnyScript {
        var pages: [String: Data]
        var worker: (path: String, data: Data)?

        init(source: String, variants: inout any UnkeyedDecodingContainer) throws {
            let isWindowScript = source.hasSuffix(".window.js")
            let stem = String(source.dropLast(3))
            let windowPath = stem + ".html"
            let workerPath = stem + ".worker.html"
            // A null URL with jsshell: true denotes the original .any.js file.
            var unlisted: Set<String?> =
                isWindowScript
                ? [windowPath]
                : [
                    windowPath, workerPath, stem + ".sharedworker.html", stem + ".serviceworker.html", nil,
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
                    item.isAtEnd, unlisted.remove(url) != nil,
                    metadata == nil || metadata == values
                else { throw InvalidManifest("Unsupported variant for \(source)") }
                metadata = values
                if let url {
                    if url != windowPath && url != workerPath { print("WPT omitted worker variant \(url)") }
                } else {
                    print("WPT omitted JS shell variant \(source)")
                }
            }
            guard let metadata, !unlisted.contains(windowPath) else {
                throw InvalidManifest("Missing \(windowPath)")
            }
            let hasWorker = !isWindowScript && !unlisted.contains(workerPath)

            func tag(_ path: String) throws -> String {
                guard path.hasSuffix(".js"), !path.hasPrefix("//"),
                    path.allSatisfy({ $0.isLetter || $0.isNumber || "/._-".contains($0) })
                else { throw InvalidManifest("Unsupported script path \(path)") }
                return "<script src=\"\(path)\"></script>"
            }
            var title = ""
            var scripts: [String] = []
            var imports: [String] = []
            for pair in metadata {
                guard pair.count == 2 else { throw InvalidManifest("Invalid metadata for \(source)") }
                switch pair[0] {
                case "global":
                    guard !isWindowScript else {
                        throw InvalidManifest("Unsupported global metadata for \(source)")
                    }
                    let globals = pair[1].split(separator: ",").map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }
                    guard globals.contains("window"),
                        !hasWorker || globals.contains("worker") || globals.contains("dedicatedworker")
                    else { throw InvalidManifest("Inconsistent globals for \(source)") }
                case "title":
                    let text = pair[1].replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                    title = "<title>\(text)</title>"
                    let literal = try String(decoding: JSONEncoder().encode(pair[1]), as: UTF8.self)
                    imports.append("self.META_TITLE = \(literal);")
                case "script":
                    scripts.append(try tag(pair[1]))
                    imports.append("importScripts(\"\(pair[1])\");")
                default:
                    throw InvalidManifest("Unsupported \(pair[0]) metadata for \(source)")
                }
            }

            func global(worker: Bool) -> String {
                """
                self.GLOBAL = {
                  isWindow: function() { return \(!worker); },
                  isWorker: function() { return \(worker); },
                  isShadowRealm: function() { return false; }
                };
                """
            }
            let header = "<!doctype html>\n<meta charset=utf-8>\n\(title)"
            let harness = """
                <script src="/resources/testharness.js"></script>
                <script src="/resources/testharnessreport.js"></script>
                """
            let globalScript = isWindowScript ? "" : "<script>\(global(worker: false))</script>\n"
            let window = """
                \(header)
                \(globalScript)\(harness)
                \(scripts.joined(separator: "\n"))
                <div id=log></div>
                \(try tag(source))
                """
            pages = [windowPath: Data(window.utf8)]
            guard hasWorker else { return }
            let scriptPath = stem + ".worker.js"
            let driver = """
                \(header)
                \(harness)
                <div id=log></div>
                <script>fetch_tests_from_worker(new Worker("\(scriptPath)"));</script>
                """
            let script = """
                \(global(worker: true))
                importScripts("/resources/testharness.js");
                \(imports.joined(separator: "\n"))
                importScripts("\(source)");
                done();
                """
            pages[workerPath] = Data(driver.utf8)
            worker = (scriptPath, Data(script.utf8))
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
