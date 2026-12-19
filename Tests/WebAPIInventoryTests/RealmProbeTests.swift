import Foundation
import Testing

@testable import WebAPIInventory

struct RealmProbeTests {
    @Test(arguments: ["https://probe.test/file", "http://other.test/"])
    func blocksOutboundRequests(_ address: String) async throws {
        let session = URLSession(configuration: RealmProbe.offlineConfiguration())
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: address))
        let error = await #expect(throws: URLError.self) {
            _ = try await session.data(from: url)
        }
        #expect(error?.code == .notConnectedToInternet)
    }

    @Test(arguments: [true, false], [true, false])
    func capturesActualHostAndSecureContext(worker: Bool, secure: Bool) async throws {
        let snapshot = try await RealmProbe.capture(
            interfaces: [
                "Animation", "AnimationEvent", "AnimationPlaybackEvent",
                "CDATASection", "CSSConditionRule", "CSSKeyframeRule", "CSSKeyframesRule", "CSSMediaRule",
                "CloseEvent", "CompressionStream", "Crypto", "DecompressionStream", "Document",
                "FormDataEvent",
                "HTMLDialogElement", "HTMLInputElement", "Location", "MediaList", "MimeTypeArray",
                "NavigatorUAData", "Node",
                "PerformanceMeasure",
                "PerformanceNavigationTiming", "PerformanceResourceTiming", "PermissionsPolicy",
                "PluginArray",
                "ProcessingInstruction",
                "RTCDataChannel", "RTCDataChannelEvent", "RTCIceCandidate", "RTCPeerConnection",
                "RTCPeerConnectionIceErrorEvent", "RTCPeerConnectionIceEvent", "RTCSessionDescription",
                "ReadableStreamBYOBRequest", "StorageEvent",
                "SubmitEvent", "TransitionEvent", "URL", "URLSearchParams", "UserActivation", "ValidityState",
                "WebAssembly.Instance", "WebAssembly.Module", "WebSocket", "Worker", "XMLDocument",
            ],
            worker: worker,
            secure: secure
        )

        #expect(snapshot.global["fetch"]?.callable == true)
        if worker {
            #expect(snapshot.global["importScripts"]?.callable == true)
            #expect(snapshot.global["document"] == nil)
            #expect(snapshot.global["Image"] == nil)
            #expect(snapshot.global["PerformanceNavigationTiming"] == nil)
            #expect(snapshot.instances["PerformanceNavigationTiming"] == nil)
            #expect(snapshot.instances["PerformanceResourceTiming"] == nil)
            #expect(snapshot.instances["PluginArray"] == nil)
            #expect(snapshot.instances["MimeTypeArray"] == nil)
            #expect(snapshot.instances["UserActivation"] == nil)
            for name in [
                "Animation", "AnimationEvent", "AnimationPlaybackEvent", "TransitionEvent",
                "CSSKeyframesRule", "CSSKeyframeRule", "HTMLDialogElement",
                "RTCPeerConnection", "RTCDataChannel", "RTCSessionDescription", "RTCIceCandidate",
                "RTCPeerConnectionIceEvent", "RTCPeerConnectionIceErrorEvent", "RTCDataChannelEvent",
            ] {
                #expect(snapshot.instances[name] == nil, "\(name)")
                #expect(snapshot.sampleErrors[name] == nil, "\(name)")
            }
        } else {
            #expect(snapshot.global["importScripts"] == nil)
            #expect(snapshot.global["document"] != nil)
            #expect(snapshot.global["Image"]?.callable == true)
            #expect(snapshot.instances["HTMLInputElement"]?["value"] != nil)
            #expect(snapshot.instances["Location"]?["href"]?.own == true)
            #expect(snapshot.instances["UserActivation"]?["isActive"]?.accessor == true)
            #expect(snapshot.instances["PluginArray"]?["refresh"]?.callable == true)
            #expect(snapshot.instances["MimeTypeArray"]?["namedItem"]?.callable == true)
            #expect(snapshot.sampleMismatches["PluginArray"] == nil)
            #expect(snapshot.sampleMismatches["MimeTypeArray"] == nil)
            #expect(snapshot.instances["XMLDocument"]?["createCDATASection"]?.callable == true)
            #expect(snapshot.instances["CDATASection"]?["data"]?.accessor == true)
            #expect(snapshot.instances["ProcessingInstruction"]?["target"]?.accessor == true)
            #expect(snapshot.prototypes["Document"]?["nodeType"]?.own == false)
            #expect(snapshot.prototypeParents["Document"] == ["Node"])
            #expect(snapshot.instances["DOMTokenList"]?["supports"]?.callable == true)
            #expect(snapshot.instances["MutationRecord"]?["addedNodes"] != nil)
            #expect(snapshot.instances["ResizeObserverEntry"]?["contentRect"] != nil)
            #expect(snapshot.instances["ResizeObserverSize"]?["inlineSize"] != nil)
            #expect(snapshot.instances["IntersectionObserverEntry"]?["target"] != nil)
            #expect(snapshot.instances["PopStateEvent"]?["state"] != nil)
            #expect(snapshot.prototypeParents["PerformanceNavigationTiming"] == ["PerformanceResourceTiming"])
            #expect(snapshot.instances["PerformanceNavigationTiming"]?["criticalCHRestart"]?.accessor == true)
            #expect(snapshot.instances["PerformanceResourceTiming"]?["responseStatus"]?.accessor == true)
            #expect(snapshot.sampleMismatches["PerformanceNavigationTiming"] == nil)
            #expect(snapshot.sampleMismatches["PerformanceResourceTiming"] == nil)
            for (name, member) in [
                ("Animation", "playState"), ("AnimationEvent", "animationName"),
                ("AnimationPlaybackEvent", "currentTime"), ("TransitionEvent", "propertyName"),
                ("CSSKeyframesRule", "appendRule"), ("CSSKeyframeRule", "keyText"),
                ("HTMLDialogElement", "showModal"),
                ("RTCPeerConnection", "createDataChannel"), ("RTCDataChannel", "readyState"),
                ("RTCSessionDescription", "sdp"), ("RTCIceCandidate", "candidate"),
                ("RTCPeerConnectionIceEvent", "candidate"),
                ("RTCPeerConnectionIceErrorEvent", "errorCode"), ("RTCDataChannelEvent", "channel"),
            ] {
                #expect(snapshot.instances[name]?[member] != nil, "\(name).\(member)")
                #expect(snapshot.sampleErrors[name] == nil, "\(name)")
                #expect(snapshot.sampleMismatches[name] == nil, "\(name)")
            }
        }
        if secure {
            #expect(snapshot.instances["Crypto"]?["randomUUID"]?.callable == true)
            #expect(snapshot.prototypes["Crypto"]?["randomUUID"]?.own == true)
            #expect(snapshot.instances["NavigatorUAData"]?["brands"]?.accessor == true)
            #expect(snapshot.sampleMismatches["NavigatorUAData"] == nil)
        } else {
            #expect(snapshot.instances["Crypto"]?["randomUUID"] == nil)
            #expect(snapshot.prototypes["Crypto"]?["randomUUID"] == nil)
            #expect(snapshot.instances["NavigatorUAData"] == nil)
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
            ("CompressionStream", "readable"), ("DecompressionStream", "writable"),
        ] {
            #expect(snapshot.instances[name]?[member] != nil, "\(name).\(member)")
            #expect(snapshot.sampleErrors[name] == nil, "\(name)")
            #expect(snapshot.sampleMismatches[name] == nil, "\(name)")
        }
        for (name, member) in [
            ("CSSConditionRule", "conditionText"), ("CSSMediaRule", "media"), ("MediaList", "mediaText"),
            ("PermissionsPolicy", "allowsFeature"),
            ("SubmitEvent", "submitter"), ("ValidityState", "valid"),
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
