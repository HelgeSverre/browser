import ConformanceSupport
import Foundation
import Synchronization

class OfflineTransport: OfflineFixtureTransport, @unchecked Sendable {
    // URLProtocol runs outside the test task. The serialized runner attributes missing
    // resources to the active test, including failed worker imports and fetches.
    private static let missing = Mutex<Set<String>>([])

    struct MissingResources: Error, Equatable {
        let urls: [String]
    }

    static func checkResources() throws {
        let urls = missing.withLock { urls in
            defer { urls.removeAll() }
            return urls.sorted()
        }
        if !urls.isEmpty { throw MissingResources(urls: urls) }
    }

    override class func response(for request: URLRequest) throws -> (body: Data, contentType: String?)? {
        if let url = request.url, url.path == "/xhr/resources/inspect-headers.py" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let filterName = items.first(where: { $0.name == "filter_name" })?.value?.lowercased() ?? ""
            let filterValue = items.first(where: { $0.name == "filter_value" })?.value ?? ""
            var output = ""
            for (name, value) in (request.allHTTPHeaderFields ?? [:]).sorted(by: { $0.key < $1.key }) {
                if !filterValue.isEmpty {
                    if value == filterValue { output += "\(name)," }
                } else if name.lowercased() == filterName {
                    output += "\(name): \(value)\n"
                }
            }
            return (Data(output.utf8), "text/plain; charset=utf-8")
        }
        return try super.response(for: request)
    }

    override class func responseBody(path: String) throws -> Data? {
        if path == "/resources/testharnessreport.js" {
            // WPT reserves this URL for integration with the browser's test driver.
            return Data(
                """
                setup({output: false});
                (function() {
                    let allowsUncaught = false;
                    // testharness keeps explicit options across setup calls,
                    // but the start callback receives only the last object.
                    function remember(properties) {
                        if (properties && Object.prototype.hasOwnProperty.call(properties, "allow_uncaught_exception"))
                            allowsUncaught = properties.allow_uncaught_exception === true;
                    }
                    const configure = setup;
                    function trackSetup(first, second) {
                        remember(arguments.length === 2 ? second : first);
                        return configure.apply(this, arguments);
                    }
                    window.setup = trackSetup;
                    add_start_callback(remember);
                    add_result_callback(function() {
                        if (window.setup === trackSetup) window.setup = configure;
                    });
                    add_completion_callback(function(tests, status) {
                        document.title = JSON.stringify({
                            status: status.status,
                            message: status.message,
                            allowsUncaught: allowsUncaught,
                            tests: tests.map(function(t) {
                                return {name: t.name, status: t.status, message: t.message};
                            })
                        });
                    });
                })();
                """.utf8
            )
        }
        return try Manifest.loaded.get().files[path]
    }

    override class func unavailable(_ url: URL?) {
        let request = url?.absoluteString ?? "Missing URL"
        _ = missing.withLock { $0.insert(request) }
    }
}
