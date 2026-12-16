import ConformanceSupport
import Foundation

final class OfflineTransport: OfflineFixtureTransport, @unchecked Sendable {
    override class func responseBody(path: String) throws -> Data? {
        if path == "/resources/testharnessreport.js" {
            // WPT reserves this URL for integration with the browser's test driver.
            return Data(
                """
                setup({output: false});
                add_completion_callback(function(tests, status) {
                    document.title = JSON.stringify({
                        status: status.status,
                        message: status.message,
                        tests: tests.map(function(t) {
                            return {name: t.name, status: t.status, message: t.message};
                        })
                    });
                });
                """.utf8
            )
        }
        return try Manifest.loaded.get().files[path]
    }
}
