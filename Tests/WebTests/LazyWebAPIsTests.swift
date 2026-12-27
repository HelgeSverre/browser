import Foundation
import Networking
import Testing

@testable import Web

@Suite struct LazyWebAPIsTests {
    private func run(
        _ script: String,
        url: URL = URL(string: "https://example.test/")!
    ) async throws -> String {
        let page = Page(
            html: "<!doctype html><html><head></head><body><script>\(script)</script></body></html>",
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(configuration: .ephemeral))
        return page.title ?? ""
    }

    @Test func lazyWindowAndNavigatorInterfacesPreserveDescriptorsAndOrder() async throws {
        let result = try await run(
            """
            const before = Object.getOwnPropertyNames(window);
            const required = [
              "Crypto", "crypto", "CryptoKey", "SubtleCrypto",
              "Cache", "CacheStorage", "caches",
              "TaskController", "Scheduler", "scheduler",
              "FileReader", "IDBFactory", "indexedDB",
              "Notification", "SpeechSynthesis", "speechSynthesis",
              "WebGLRenderingContext", "WebGL2RenderingContext",
              "MediaSource", "Gamepad", "MediaSession",
              "MediaStream", "CanvasCaptureMediaStreamTrack", "AudioContext",
              "MediaDevices", "CookieStore", "cookieStore",
              "Clipboard", "ClipboardItem", "WakeLock",
              "DOMParser", "XMLSerializer",
              "History", "history", "Navigation", "navigation",
              "TextTrack", "VTTCue", "Screen", "screen",
              "RTCPeerConnection", "RTCError",
            ];
            let status = "ok";
            for (const name of required) {
              if (!before.includes(name)) { status = "missing:" + name; break; }
              if (!(name in window)) { status = "not-in:" + name; break; }
            }
            if (status === "ok") {
              const ctorDesc = Object.getOwnPropertyDescriptor(window, "RTCPeerConnection");
              if (ctorDesc.writable !== true || ctorDesc.enumerable !== false || ctorDesc.configurable !== true || typeof ctorDesc.value !== "function") {
                status = "bad-ctor-desc";
              }
              const historyDesc = Object.getOwnPropertyDescriptor(window, "history");
              if (historyDesc.writable !== false || historyDesc.enumerable !== true || historyDesc.configurable !== true || typeof historyDesc.value !== "object") {
                status = "bad-history-desc";
              }
              const cryptoDesc = Object.getOwnPropertyDescriptor(window, "crypto");
              if (typeof cryptoDesc.get !== "function" || cryptoDesc.set !== undefined || cryptoDesc.enumerable !== true || cryptoDesc.configurable !== true) {
                status = "bad-crypto-desc";
              }
              const screenDesc = Object.getOwnPropertyDescriptor(window, "screen");
              if (typeof screenDesc.get !== "function" || typeof screenDesc.set !== "function" || screenDesc.enumerable !== true || screenDesc.configurable !== true) {
                status = "bad-screen-desc";
              }
              if (!(crypto.subtle instanceof SubtleCrypto)) status = "bad-subtle";
              if (!(navigator.clipboard instanceof Clipboard)) status = "bad-clipboard";
              if (!(navigator.mediaSession instanceof MediaSession)) status = "bad-mediasession";
              if (!(navigator.mediaDevices instanceof MediaDevices)) status = "bad-mediadevices";
              if (!(navigator.wakeLock instanceof WakeLock)) status = "bad-wakelock";
              if (!Array.isArray(navigator.getGamepads())) status = "bad-gamepads";
              if (Object.getPrototypeOf(AudioContext.prototype) !== BaseAudioContext.prototype) status = "bad-audio-proto";
              if (Object.getPrototypeOf(RTCPeerConnection.prototype) !== EventTarget.prototype) status = "bad-rtc-proto";
              if (delete window.RTCPeerConnection !== true) status = "bad-delete";
              if ("RTCPeerConnection" in window) status = "still-in-after-delete";
            }
            const after = Object.getOwnPropertyNames(window);
            const expected = before.filter(name => name !== "RTCPeerConnection");
            if (status === "ok" && JSON.stringify(expected) !== JSON.stringify(after)) {
              status = "order-changed";
            }
            document.title = status;
            """
        )
        #expect(result == "ok")
    }

    @Test func lazyInterfacesRemainUsableAfterGlobalOverwriteOrDeletion() async throws {
        let result = try await run(
            """
            let status = "ok";
            const origFreeze = Object.freeze;
            Object.freeze = () => { throw new Error("freeze hijacked"); };
            delete window.crypto;
            window.crypto = {};
            if (typeof SubtleCrypto !== "function") status = "missing-subtle";
            else if (typeof CryptoKey !== "function") status = "missing-cryptokey";
            else if (typeof Notification !== "function") status = "missing-notification";
            else if (typeof CookieStore !== "function") status = "missing-cookiestore";
            else if (typeof MediaMetadata !== "function") status = "missing-metadata";
            else {
              const langs = navigator.languages;
              if (!Array.isArray(langs) || !Object.isFrozen(langs)) status = "unfrozen-langs";
            }
            Object.freeze = origFreeze;
            document.title = status;
            """
        )
        #expect(result == "ok")
    }

    @Test func navigatorSubInterfacesAndPermissionsWorkBeforeMediaDevicesAccess() async throws {
        let result = try await run(
            """
            let status = "ok";
            if (!(navigator.locks instanceof LockManager)) status = "bad-locks";
            else if (!(navigator.storage instanceof StorageManager)) status = "bad-storage";
            else if (!(navigator.mediaCapabilities instanceof MediaCapabilities)) status = "bad-mc";
            else if (!(navigator.plugins instanceof PluginArray)) status = "bad-plugins";
            else if (!(navigator.mimeTypes instanceof MimeTypeArray)) status = "bad-mimetypes";
            else if (!(navigator.geolocation instanceof Geolocation)) status = "bad-geo";
            else if (!(navigator.userActivation instanceof UserActivation)) status = "bad-ua";
            navigator.permissions.query({ name: "camera" }).then(
              cam => { document.title = status === "ok" ? "cam:" + cam.state : status; },
              err => { document.title = "err:" + err; }
            );
            """
        )
        #expect(result == "cam:denied")
    }

    @Test func lazyWindowAndWorkerSecurityGatingMatchesContext() async throws {
        let insecure = try await run(
            """
            const checks = [
              !("caches" in window),
              !("cookieStore" in window),
              !("clipboard" in navigator),
              !("wakeLock" in navigator),
              !("mediaDevices" in navigator),
              !("SubtleCrypto" in window),
              !("CryptoKey" in window),
              !("locks" in navigator),
              !("storage" in navigator),
              typeof Crypto === "function",
              typeof crypto.getRandomValues === "function",
              typeof crypto.randomUUID === "undefined",
              typeof crypto.subtle === "undefined",
            ];
            document.title = String(checks.every(Boolean));
            """,
            url: URL(string: "http://example.test/")!
        )
        #expect(insecure == "true")
    }

    @Test func lazyDOMCSSOMAndCoreSubsystemsPreserveSemanticsAndDeletes() async throws {
        let result = try await run(
            """
            let status = "ok";
            const names = Object.getOwnPropertyNames(window);
            const required = [
              "HTMLDivElement", "HTMLImageElement", "Image", "HTMLAudioElement", "Audio",
              "HTMLOptionElement", "Option", "HTMLCanvasElement",
              "SVGElement", "SVGSVGElement", "SVGPathElement", "SVGNumber",
              "CSSRule", "CSSStyleRule", "CSS", "CSSStyleSheet", "CSSStyleDeclaration",
              "StylePropertyMap", "DOMTokenList", "Highlight", "HighlightRegistry",
              "DOMMatrix", "DOMMatrixReadOnly", "SVGMatrix", "WebKitCSSMatrix",
              "WebAssembly", "Performance", "performance", "PerformanceObserver",
              "ReportingObserver", "Report", "Animation", "KeyframeEffect",
              "MouseEvent", "PointerEvent", "KeyboardEvent", "DataTransfer",
              "Path2D", "ImageData", "OffscreenCanvas", "WebGLRenderingContext",
            ];
            for (const name of required) {
              if (!names.includes(name)) { status = "missing:" + name; break; }
            }
            if (status === "ok") {
              delete window.HTMLDivElement;
              window.HTMLSpanElement = 42;
              delete window.Image;
              delete window.MouseEvent;
              delete window.SVGPathElement;
              delete window.CSS;
              delete window.CSSRule;

              const div = document.createElement("div");
              const span = document.createElement("span");
              const img = document.createElement("img");
              const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
              div.dispatchEvent(new CustomEvent("x"));
              new Highlight();
              const sheet = new CSSStyleSheet();
              sheet.insertRule(".a { color: red; }", 0);
              const rule = sheet.cssRules[0];

              if ("HTMLDivElement" in window) status = "resurrected:HTMLDivElement";
              else if (window.HTMLSpanElement !== 42) status = "overwrote:HTMLSpanElement";
              else if ("Image" in window) status = "resurrected:Image";
              else if ("MouseEvent" in window) status = "resurrected:MouseEvent";
              else if ("SVGPathElement" in window) status = "resurrected:SVGPathElement";
              else if ("CSS" in window) status = "resurrected:CSS";
              else if ("CSSRule" in window) status = "resurrected:CSSRule";
              else if (Object.getPrototypeOf(div).constructor.name !== "HTMLDivElement") status = "bad-div-ctor";
              else if (!(img instanceof HTMLImageElement)) status = "bad-img-instanceof";
              else if (!(path instanceof SVGGeometryElement)) status = "bad-svg-instanceof";
              else if (!(rule instanceof CSSStyleRule)) status = "bad-rule-instanceof";
              else if (Object.getPrototypeOf(CSSStyleRule.prototype) !== CSSGroupingRule.prototype) status = "bad-rule-chain";
              else if (Object.getPrototypeOf(PointerEvent.prototype).constructor.name !== "MouseEvent") status = "bad-pointer-parent";
              else if (Object.getPrototypeOf(Object.getPrototypeOf(PointerEvent.prototype)) !== UIEvent.prototype) status = "bad-pointer-chain";
              else if (!(new DOMMatrix() instanceof DOMMatrixReadOnly)) status = "bad-matrix-instanceof";
              else if (SVGMatrix !== DOMMatrix || WebKitCSSMatrix !== DOMMatrix) status = "bad-matrix-alias";
              else if (typeof WebAssembly.compile !== "function") status = "bad-wasm";
              else if (!(performance instanceof Performance)) status = "bad-perf";
              else if (typeof performance.now() !== "number") status = "bad-perf-now";
              else if (typeof ReportingObserver !== "function") status = "bad-reporting";
              else if (typeof Animation !== "function") status = "bad-animation";
              else if (!(div.classList instanceof DOMTokenList)) status = "bad-tokenlist";
              else if (Object.getOwnPropertyDescriptor(window, "HTMLButtonElement").enumerable !== false) status = "bad-enum";
              else if (Object.getOwnPropertyDescriptor(window, "HTMLButtonElement").writable !== true) status = "bad-writable";
              else if (Object.getOwnPropertyDescriptor(window, "HTMLButtonElement").configurable !== true) status = "bad-config";
              else if (Object.getOwnPropertyDescriptor(window, "performance").get === undefined) status = "bad-perf-desc";
            }
            const after = Object.getOwnPropertyNames(window);
            const removed = new Set(["HTMLDivElement", "Image", "MouseEvent", "SVGPathElement", "CSS", "CSSRule"]);
            const expected = names.filter(name => !removed.has(name));
            if (status === "ok" && JSON.stringify(expected) !== JSON.stringify(after)) {
              status = "order-changed";
            }
            document.title = status;
            """
        )
        #expect(result == "ok")
    }
}
