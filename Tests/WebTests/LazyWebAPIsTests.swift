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
}
