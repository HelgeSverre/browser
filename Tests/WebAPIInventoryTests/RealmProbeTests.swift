import Foundation
import Testing

@testable import WebAPIInventory

struct RealmProbeTests {
    @Test func blocksOutboundRequests() async throws {
        let session = URLSession(configuration: RealmProbe.offlineConfiguration())
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://probe.test/file"))
        let error = await #expect(throws: URLError.self) {
            _ = try await session.data(from: url)
        }
        #expect(error?.code == .notConnectedToInternet)
    }

    @Test(arguments: [true, false], [true, false])
    func capturesActualHostAndSecureContext(worker: Bool, secure: Bool) async throws {
        let snapshot = try await RealmProbe.capture(
            interfaces: [
                "CloseEvent", "Crypto", "Document", "FormDataEvent", "HTMLInputElement", "Location", "Node",
                "PerformanceMeasure", "ReadableStreamBYOBRequest", "StorageEvent", "URL", "URLSearchParams",
                "WebAssembly.Instance", "WebAssembly.Module", "WebSocket", "Worker",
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
            #expect(snapshot.prototypeParents["Document"] == ["Node"])
            #expect(snapshot.instances["DOMTokenList"]?["supports"]?.callable == true)
            #expect(snapshot.instances["MutationRecord"]?["addedNodes"] != nil)
            #expect(snapshot.instances["ResizeObserverEntry"]?["contentRect"] != nil)
            #expect(snapshot.instances["ResizeObserverSize"]?["inlineSize"] != nil)
            #expect(snapshot.instances["IntersectionObserverEntry"]?["target"] != nil)
            #expect(snapshot.instances["PopStateEvent"]?["state"] != nil)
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
        #expect(snapshot.instances["File"]?["name"] != nil)
        #expect(snapshot.instances["PerformanceMeasure"]?["detail"]?.accessor == true)
        if !worker || snapshot.prototypes["Worker"] != nil {
            #expect(snapshot.instances["Worker"]?["terminate"]?.callable == true)
            #expect(snapshot.sampleMismatches["Worker"] == nil)
        }
        for (name, member) in [
            ("WebSocket", "close"), ("CloseEvent", "code"),
            ("ReadableStreamBYOBRequest", "respond"), ("StorageEvent", "key"), ("FormDataEvent", "formData"),
        ] where snapshot.prototypes[name] != nil {
            #expect(snapshot.instances[name]?[member] != nil, "\(name).\(member)")
            #expect(snapshot.sampleMismatches[name] == nil)
        }
    }

    @Test func preservesSampleFailuresAndReflectsAccessorsWithoutCallingThem() async throws {
        let snapshot = try await RealmProbe.capture(
            interfaces: ["</script>", "MissingInterface", "URL"],
            worker: false,
            secure: true,
            samples: [
                "Absent": "undefined",
                "Invalid": "(() => { throw new TypeError(); })()",
                "Plain": "({})",
                "Stringifier": "Object.create({ toString() { return 'value'; } })",
                "URL": "({ get value() { throw new Error(); } })",
            ]
        )

        #expect(snapshot.global["MissingInterface"] == nil)
        #expect(snapshot.sampleErrors == ["Absent": "undefined", "Invalid": "TypeError"])
        #expect(snapshot.sampleMismatches["URL"] != nil)
        #expect(snapshot.instances["URL"]?["value"]?.accessor == true)
        #expect(snapshot.instances["Plain"]?["toString"] == nil)
        #expect(snapshot.instances["Stringifier"]?["toString"]?.callable == true)
        #expect(snapshot.instances["Stringifier"]?["toString"]?.own == false)
        #expect(snapshot.instances["URL"]?["value"]?.own == true)
    }
}
