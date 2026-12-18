import ConformanceSupport
import Foundation
import Synchronization

final class OfflineTransport: OfflineFixtureTransport, @unchecked Sendable {
    // URLProtocol runs outside the test task. The serialized runner attributes missing
    // resources to the active page, including failed worker imports and fetches.
    private static let missing = Mutex<Set<String>>([])

    struct MissingResources: Error, Equatable {
        let paths: [String]
    }

    static func checkResources() throws {
        let paths = missing.withLock { paths in
            defer { paths.removeAll() }
            return paths.sorted()
        }
        if !paths.isEmpty { throw MissingResources(paths: paths) }
    }

    override class func responseBody(path: String) throws -> Data? {
        if path == "/resources/testharnessreport.js" {
            // WPT reserves this URL for integration with the browser's test driver.
            return Data(
                """
                setup({output: false});
                (function() {
                    let allowsUncaught = false;
                    add_start_callback(function(properties) {
                        allowsUncaught = properties.allow_uncaught_exception === true;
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
        let data = try Manifest.loaded.get().files[path]
        // The transport probes for optional header sidecars on every response.
        if data == nil && !path.hasSuffix(".headers") {
            _ = missing.withLock { $0.insert(path) }
        }
        return data
    }
}
