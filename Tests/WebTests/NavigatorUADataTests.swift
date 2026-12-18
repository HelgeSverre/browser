import Foundation
import Networking
import Testing
import Web

@Suite struct NavigatorUADataTests {
    @Test(arguments: [false, true])
    func navigatorHintsFollowRealmSecurity(secure: Bool) async throws {
        let check = """
            (() => {
              if (typeof NavigatorUAData !== "function") return false;
              if (!\(secure)) {
                return !("userAgentData" in navigator) && !("deviceMemory" in navigator);
              }
              const data = navigator.userAgentData, brands = data.brands;
              const copy = data.toJSON();
              copy.brands[0].version = "changed";
              return data instanceof NavigatorUAData && data.brands === brands && Object.isFrozen(brands)
                && brands[0].version !== "changed" && !Object.isFrozen(copy.brands)
                && JSON.stringify(data) === JSON.stringify({brands, mobile: false, platform: navigator.platform})
                && navigator.deviceMemory === \(ClientHintPreferences.deviceMemory);
            })()
            """
        let page = Page(
            html: "<script>document.title = String(\(check))</script>",
            url: URL(string: secure ? "https://example.test/" : "http://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true")
        let worker = DedicatedWorkerRuntime(isSecureContext: secure)
        defer { worker.terminate() }
        #expect(await worker.run(check) == .value("true"))
    }

    @Test(arguments: ["https://example.test/", "file:///example.html"])
    func permissionTaskOutlivesItsReceiver(address: String) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  navigator.userAgentData.getHighEntropyValues(["architecture"]).then(value => {
                    document.title = typeof value.architecture;
                  });
                  delete Navigator.prototype.userAgentData;
                </script>
                """,
            url: URL(string: address)!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "string")
    }

    @Test func highEntropyValuesConvertHintsBeforeQueuingPermissionTask() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const data = navigator.userAgentData, marker = {};
                  function* hints() {
                    yield {toString() { document.title = "converted"; return "fullVersionList"; }};
                    yield "uaFullVersion";
                    yield "unknown";
                    yield "uaFullVersion";
                  }
                  data.getHighEntropyValues(hints()).then(value => {
                    const product = value.fullVersionList.find(entry => entry.brand === "Browser");
                    if (value.uaFullVersion === product.version && !("architecture" in value)
                        && !("unknown" in value)) document.title += " resolved";
                  });
                  const rejects = [
                    data.getHighEntropyValues(),
                    data.getHighEntropyValues("model"),
                    data.getHighEntropyValues.call({}, []),
                    data.getHighEntropyValues([Symbol()]),
                    data.getHighEntropyValues([{toString() { throw marker; }}])
                  ];
                  Promise.allSettled(rejects).then(results => {
                    if (results.every(({status, reason}, i) => status === "rejected" &&
                        (i === 4 ? reason === marker : reason instanceof TypeError))) {
                      document.title += " rejected";
                    }
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "converted rejected")
        while let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.title == "converted rejected resolved")
    }
}
