import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

struct MIDIAccessTests {
    private let input = MIDIEndpoint(id: "a", direction: .input, name: "Keys")
    private let output = MIDIEndpoint(id: "b", direction: .output, kind: .virtualCable)
    private let synth = MIDIEndpoint(
        id: "c",
        direction: .output,
        kind: .softwareSynthesizer,
        manufacturer: "Test",
        version: "2"
    )

    private final class Window {
        let page = Page(html: "<script>var log = []</script>", url: URL(string: "https://page.test/")!)
        let host = NavigatorCoordinationTests.ObservablePermissionProvider()
        let session = BrowserSession()
        let devices: TestMIDIDevices
        let ordinary = ScriptPermissionKey(
            name: "midi",
            site: "https://page.test",
            origin: "https://page.test",
            sysex: false
        )
        var exclusive: ScriptPermissionKey { ordinary.midi(sysex: true) }

        init(_ endpoints: [MIDIEndpoint], grant: Bool = true) async throws {
            devices = TestMIDIDevices(endpoints)
            if grant { host.set(.granted, for: exclusive) }
            page.permissions = host
            page.midiDevices = devices
            try await page.prepare(session: session, now: { [devices] in devices.now })
        }

        deinit { page.close() }

        @discardableResult
        func run(_ source: String = "") async throws -> String {
            let context = try #require(page.scripts?.context)
            if !source.isEmpty { _ = try context.evaluate(source) }
            while try await page.runDueTask(session: session) != nil {}
            #expect(page.diagnostics.isEmpty, Comment(rawValue: "\(page.diagnostics)"))
            return try context.evaluate("log.join('|')").description
        }
    }

    @Test func concurrentRequestsWaitForPermissionBeforeDiscoveryAndRespectDismissal() async throws {
        let window = try await Window([input], grant: false)
        let initial = try await window.run(
            """
            var log = [], access = [];
            function ask(sysex) {
              navigator.requestMIDIAccess({sysex}).then(a => {
                access.push(a);
                log.push(a.sysexEnabled + "/" + a.inputs.size);
              }, e => log.push(e.name));
            }
            ask(false); ask(false); ask(true);
            """
        )
        #expect(initial.isEmpty)
        #expect(window.host.prompts == [window.ordinary, window.exclusive])
        #expect(window.devices.discoveries == 0)
        try window.host.reply(.prompt, to: window.exclusive)
        #expect(try await window.run() == "NotAllowedError")
        #expect(window.devices.discoveries == 0)
        try window.host.reply(.granted, to: window.ordinary)
        #expect(try await window.run() == "NotAllowedError|false/1|false/1")
        #expect(window.devices.activeSessions == 2)
        #expect(
            try await window.run(
                "log = [access[0] !== access[1], access[0].inputs.get('a') !== access[1].inputs.get('a')]"
            ) == "true|true"
        )
        window.host.set(.denied, for: window.ordinary)
        #expect(try await window.run("log = []; ask(true)") == "NotAllowedError")
        #expect(window.devices.discoveries == 2)
        #expect(window.devices.activeSessions == 0)
    }

    @Test func startupErrorsAreDistinctFromAnEmptySystem() async throws {
        let window = try await Window([])
        window.devices.initializationError = .initializationFailed
        let first = try await window.run(
            """
            var log = [];
            function ask() {
              navigator.requestMIDIAccess().then(a => log.push(a.inputs.size + a.outputs.size),
                e => log.push(e instanceof DOMException && e.name));
            }
            ask();
            """
        )
        #expect(first == "InvalidStateError")
        window.devices.initializationError = .unsupported
        #expect(try await window.run("ask()") == "InvalidStateError|NotSupportedError")
        window.devices.initializationError = nil
        #expect(try await window.run("ask()") == "InvalidStateError|NotSupportedError|0")
    }

    @Test func mapsExposeTypedPortsAndFilterOnlySoftwareSynthesizers() async throws {
        let window = try await Window([input, output, synth])
        let result = try await window.run(
            """
            var log = [], basic, full;
            Promise.all([navigator.requestMIDIAccess(), navigator.requestMIDIAccess({software:1, sysex:true})])
              .then(([a,b]) => {
                basic = a; full = b;
                const m = a.inputs, n = b.outputs, i = m.get("a"), o = n.get("b"), s = n.get("c");
                log.push(i instanceof MIDIInput && i instanceof MIDIPort && i instanceof EventTarget,
                  o instanceof MIDIOutput && !(o instanceof MIDIInput),
                  i.name, i.type, i.manufacturer === null && o.name === null && o.version === null,
                  s.manufacturer, s.version, s.type, i.state, i.connection);
                log.push(m.size, a.outputs.size, n.size, [...m.keys()], [...n.values()].map(p=>p.id),
                  [...n].map(([k,p])=>k === p.id), n.has("c"), a.outputs.get("c") === undefined,
                  a.outputs.get("b").id === o.id, n[Symbol.iterator] === n.entries);
                n.forEach(function (v,k,map) { log.push(this === i && map === n && map.get(k) === v); }, i);
                log.push([m,n].every(map => !("set" in map || "delete" in map || "clear" in map)));
                const e = new MIDIConnectionEvent("change", {bubbles:true, cancelable:true, port:i});
                log.push(e instanceof Event && e.bubbles && e.cancelable && e.port === i && !e.isTrusted,
                  new MIDIConnectionEvent("change").port === null);
                for (const invalid of [()=>new MIDIPort(), ()=>new MIDIAccess(),
                    ()=>new MIDIConnectionEvent("x", {port:{}}), ()=>MIDIInputMap.prototype.get.call(n,"a")]) {
                  try { invalid(); log.push(false); } catch (e) { log.push(e instanceof TypeError); }
                }
              });
            """
        )
        #expect(
            result
                == "true|true|Keys|input|true|Test|2|output|connected|closed|1|1|2|a|b,c|true,true|true|true|true|true|true|true|true|true|true|true|true|true|true"
        )
        window.devices.endpoints = [input, output]
        #expect(
            try await window.run("log = []; full.onstatechange = e => log.push(e.port.id, full.outputs.size)")
                == "c|1"
        )
        window.devices.endpoints = [input, output, synth]
        #expect(try await window.run("basic.onstatechange = () => log.push('unexpected')") == "c|1|c|2")
    }

    @Test func repeatedCommandsResolveWithThePortAndOnlyTransitionsNotify() async throws {
        let window = try await Window([input])
        let log = try await window.run(
            """
            var log = [], port, access;
            navigator.requestMIDIAccess().then(async a => {
              access = a;
              port = a.inputs.get("a");
              const record = e => log.push([e.target === port ? "port" : "access",
                e instanceof MIDIConnectionEvent && e.port === port && e.currentTarget === e.target,
                port.connection].join("/"));
              port.addEventListener("statechange", record);
              a.onstatechange = record;
              const tasks = [port.open(), port.open(), port.close(), port.close(), port.open()];
              log.push((await Promise.all(tasks)).every(p => p === port));
              await port.open();
              await port.close();
              await port.close();
              log.push(port.connection);
            });
            """
        )
        let opened = "port/true/open|access/true/open"
        let closed = "port/true/closed|access/true/closed"
        #expect(log == [opened, closed, opened, "true", closed, "closed"].joined(separator: "|"))
        window.devices.busy = ["a"]
        let busy = try await window.run(
            """
            log = [];
            Promise.allSettled([port.open(), port.open()]).then(results =>
              log.push(...results.map(r => r.reason.name), port.connection));
            """
        )
        #expect(busy == "NotAllowedError|NotAllowedError|closed")
        window.devices.busy = []
        #expect(try await window.run("log = []; port.open()") == opened)
    }

    @Test(arguments: [false, true])
    func reconnectReportsTheResultOfReopeningOncePerTarget(busy: Bool) async throws {
        let window = try await Window([input])
        try await window.run(
            """
            var log = [], port, access, map;
            navigator.requestMIDIAccess().then(async a => {
              access = a;
              map = a.inputs;
              port = await map.get("a").open();
              port.onstatechange = e => log.push(e.port === port && port.state + "/" + port.connection);
              a.addEventListener("statechange", e => log.push(e.port === port && map.has(port.id)));
            });
            """
        )
        window.devices.endpoints = []
        #expect(try await window.run() == "disconnected/pending|false")
        #expect(
            try await window.run("log = []; port.open().then(p => log.push(p === port, p.connection))")
                == "true|pending"
        )
        if busy { window.devices.busy = [input.id] }
        window.devices.deliveryPaused = true
        window.devices.endpoints = [MIDIEndpoint(id: input.id, direction: .input, name: "Back")]
        #expect(try await window.run("log = []") == "")
        window.devices.deliveryPaused = false
        #expect(try await window.run() == (busy ? "connected/closed|true" : "connected/open|true"))
        #expect(
            try await window.run("log = [map === access.inputs, port === map.get('a'), port.name]")
                == "true|true|Back"
        )
    }

    @Test func disconnectedCloseCancelsReopenAndSendImplicitlyOpens() async throws {
        let window = try await Window([output])
        let opened = try await window.run(
            """
            var log = [], port, access;
            navigator.requestMIDIAccess().then(a => {
              access = a;
              port = a.outputs.get("b");
              a.onstatechange = e => log.push(e.port.state + "/" + e.port.connection);
              port.send([0xf8]);
            });
            """
        )
        #expect(opened == "connected/open")
        #expect(window.devices.output.map(\.bytes) == [[0xf8]])
        window.devices.endpoints = []
        #expect(try await window.run("log = []") == "disconnected/pending")
        let closed = try await window.run(
            """
            log = [];
            try { port.send([0xf8]); } catch (e) { log.push(e.name); }
            Promise.all([port.close(), port.close()]).then(p => log.push(p.every(x => x === port)));
            """
        )
        #expect(closed == "InvalidStateError|disconnected/closed|true")
        window.devices.endpoints = [output]
        #expect(try await window.run("log = []") == "connected/closed")
        #expect(window.devices.output.count == 1)
    }

    @Test func inputHandlersOpenOnlyWhenRegisteredAndKeepThePortAlive() async throws {
        let window = try await Window([input])
        let first = try await window.run(
            """
            var port, record = e => log.push(e.port.connection), listen = () => {};
            navigator.requestMIDIAccess().then(a => {
              port = a.inputs.get("a");
              port.onstatechange = record;
              port.addEventListener("midimessage", listen);
            });
            """
        )
        #expect(first == "open")
        #expect(try await window.run("port.close()") == "open|closed")
        #expect(
            try await window.run("port.addEventListener('midimessage', listen); port.onstatechange = record")
                == "open|closed"
        )
        #expect(try await window.run("port.onmidimessage = listen") == "open|closed|open")
        try await window.run(
            """
            port.removeEventListener("midimessage", listen);
            port.onmidimessage = null;
            port.onstatechange = e => { log.push(e.port.state); e.port.onstatechange = null; };
            port = null;
            """
        )
        let context = try #require(window.page.scripts?.context)
        context.collectCycles()
        window.devices.endpoints = []
        #expect(try await window.run() == "open|closed|open|disconnected")
        context.collectCycles()
        #expect(window.devices.activeSessions == 0)
    }

    @Test func revocationStopsOnlyTheAffectedSessionAndDropsItsPendingReplies() async throws {
        let window = try await Window([output])
        window.host.set(.granted, for: window.ordinary)
        try await window.run(
            """
            var plain, strong, port;
            Promise.all([navigator.requestMIDIAccess(), navigator.requestMIDIAccess({sysex:true})]).then(([a,b]) => {
              plain = a; strong = b; port = b.outputs.get("b");
              b.onstatechange = e => log.push(e.port.state, e.port.connection);
              a.outputs.get("b").send([0xf8], performance.now() + 100);
            });
            """
        )
        window.devices.deliveryPaused = true
        try await window.run("port.open().then(() => log.push('opened'), e => log.push(e.name))")
        window.host.set(.prompt, for: window.exclusive)
        #expect(try await window.run() == "disconnected|closed|NotAllowedError")
        #expect(window.devices.activeSessions == 1)
        window.devices.deliveryPaused = false
        let after = try await window.run(
            """
            log = [plain.outputs.size, strong.outputs.size, strong.sysexEnabled];
            port.open().catch(e => log.push(e.name));
            """
        )
        #expect(after == "1|0|false|NotAllowedError")
        window.devices.advance(by: .milliseconds(101))
        #expect(window.devices.output.map(\.bytes) == [[0xf8]])
        window.host.set(.denied, for: window.ordinary)
        try await window.run()
        #expect(window.devices.activeSessions == 0)
    }

    @Test(arguments: [false, true])
    func detachingTheDocumentAbortsPermissionAndDiscoveryAndIgnoresLateCallbacks(duringDiscovery: Bool)
        async throws
    {
        let window = try await Window([input], grant: duringDiscovery)
        window.devices.deliveryPaused = true
        try await window.run(
            """
            navigator.requestMIDIAccess().then(() => log.push("granted"), e => log.push(e.name));
            """
        )
        #expect(window.devices.activeSessions == (duringDiscovery ? 1 : 0))
        let context = try #require(window.page.scripts?.context)
        window.page.detach()
        if !duringDiscovery { try window.host.reply(.granted, to: window.ordinary) }
        window.devices.deliveryPaused = false
        try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("log.join()").description == "AbortError")
        #expect(window.devices.activeSessions == 0)
        #expect(!window.host.hasObservers)
    }
}
