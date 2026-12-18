import Testing

@testable import WebAPIInventory

struct RealmProbeTests {
    @Test(arguments: [true, false], [true, false])
    func capturesActualHostAndSecureContext(worker: Bool, secure: Bool) async throws {
        let snapshot = try await RealmProbe.capture(
            interfaces: [
                "Crypto", "Document", "HTMLInputElement", "Location", "URL", "URLSearchParams",
                "WebAssembly.Instance", "WebAssembly.Module",
            ],
            worker: worker,
            secure: secure
        )

        #expect(snapshot.global["fetch"]?.callable == true)
        if worker {
            #expect(snapshot.global["importScripts"]?.callable == true)
            #expect(snapshot.global["document"] == nil)
            #expect(snapshot.global["Image"] == nil)
        } else {
            #expect(snapshot.global["importScripts"] == nil)
            #expect(snapshot.global["document"] != nil)
            #expect(snapshot.global["Image"]?.callable == true)
            #expect(snapshot.instances["HTMLInputElement"]?["value"] != nil)
            #expect(snapshot.instances["Location"]?["href"]?.own == true)
            #expect(snapshot.prototypes["Document"]?["nodeType"]?.own == false)
        }
        if secure {
            #expect(snapshot.instances["Crypto"]?["randomUUID"]?.callable == true)
            #expect(snapshot.prototypes["Crypto"]?["randomUUID"]?.own == true)
        } else {
            #expect(snapshot.instances["Crypto"]?["randomUUID"] == nil)
            #expect(snapshot.prototypes["Crypto"]?["randomUUID"] == nil)
        }
        #expect(snapshot.global["WebAssembly"]?.kind == "object")
        #expect(snapshot.global["WebAssembly.Module"]?.callable == true)
        #expect(snapshot.statics["WebAssembly.Module"]?["exports"]?.callable == true)
        #expect(snapshot.instances["WebAssembly.Instance"]?["exports"]?.accessor == true)
        #expect(snapshot.prototypes["URLSearchParams"]?["Symbol.iterator"]?.callable == true)
        #expect(snapshot.statics["URL"]?["canParse"]?.callable == true)
    }

    @Test func preservesSampleFailuresAndReflectsAccessorsWithoutCallingThem() async throws {
        let snapshot = try await RealmProbe.capture(
            interfaces: ["</script>", "MissingInterface", "URL"],
            worker: false,
            secure: true,
            samples: [
                "Absent": "undefined",
                "Invalid": "(() => { throw new TypeError(); })()",
                "URL": "({ get value() { throw new Error(); } })",
            ]
        )

        #expect(snapshot.global["MissingInterface"] == nil)
        #expect(snapshot.sampleErrors == ["Absent": "undefined", "Invalid": "TypeError"])
        #expect(snapshot.sampleMismatches["URL"] != nil)
        #expect(snapshot.instances["URL"]?["value"]?.accessor == true)
    }
}
