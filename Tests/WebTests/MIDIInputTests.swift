import JavaScript
import Testing

@testable import Web

extension MIDIAccessTests {
    @Test func closingOrUnpluggingDiscardsPartialInputAndPreservesTheCurrentHandler() async throws {
        let window = try await Window([input])
        try await window.run(
            """
            var port;
            navigator.requestMIDIAccess({sysex:true}).then(a => {
              port = a.inputs.get("a");
              port.onmidimessage = e => log.push("old");
              port.onmidimessage = e => log.push(e.data.join());
            });
            """
        )
        window.devices.inject([0xFA, 0xB0, 10], from: input.id)
        #expect(try await window.run() == "250")
        try await window.run("port.close()")
        window.devices.inject([0xFC], from: input.id)
        #expect(try await window.run("log = [port.connection]") == "closed")
        try await window.run("log = []; port.onmidimessage = e => log.push('new ' + e.data.join())")
        window.devices.inject([11, 0xC1, 1, 0xF0, 0x7D, 5], from: input.id)
        #expect(try await window.run() == "new 193,1")
        window.devices.endpoints = []
        window.devices.endpoints = [input]
        try await window.run("log = []")
        window.devices.inject([6, 0xF7, 0xC2, 8], from: input.id)
        #expect(try await window.run() == "new 194,8")
    }

    @Test func revocationDuringAnInputHandlerStopsTheRestOfTheBatch() async throws {
        let window = try await Window([input])
        let context = try #require(window.page.scripts?.context)
        context.setHostFunction("resetGrant") { [host = window.host, key = window.exclusive] _ in
            host.set(.prompt, for: key)
            return .undefined
        }
        try await window.run(
            """
            navigator.requestMIDIAccess({sysex:true}).then(a => {
              a.inputs.get("a").onmidimessage = e => {
                log.push(e.data.join());
                resetGrant();
              };
            });
            """
        )
        window.devices.inject([0xF8, 0xF0, 0x7D, 1, 0xF7, 0xFA], from: input.id)
        let received = try await window.run()
        #expect(received == "248")
        #expect(window.devices.activeSessions == 0)
    }

    @Test func fragmentedSysExIsPrivateToEachGrantEvenWhenSharingTheSameInput() async throws {
        let window = try await Window([input])
        window.host.set(.granted, for: window.ordinary)
        try await window.run(
            """
            var plain = [], strong = [];
            log = [plain, strong];
            Promise.all([navigator.requestMIDIAccess(), navigator.requestMIDIAccess({sysex:true})])
              .then(([a, b]) => {
                a.inputs.get("a").onmidimessage = e => plain.push(e.data.join("-"));
                b.inputs.get("a").onmidimessage = e => strong.push(e.data.join("-"));
              });
            """
        )
        window.devices.inject([0xC3, 6, 0xF0, 0x7D, 1], from: input.id)
        window.devices.inject([2, 0xF8, 3], from: input.id)
        let pending = try await window.run()
        #expect(pending == "195-6,248|195-6,248")
        window.devices.inject([4, 0xF7, 0xD1, 8], from: input.id)
        let complete = try await window.run("plain.length = strong.length = 0")
        #expect(complete == "209-8|240-125-1-2-3-4-247,209-8")

        window.devices.deliveryPaused = true
        window.devices.inject([0xF0, 0x7D, 5, 0xF7, 0xFA], from: input.id)
        window.host.set(.prompt, for: window.exclusive)
        try await window.run("plain.length = strong.length = 0")
        #expect(window.devices.activeSessions == 1)
        window.devices.deliveryPaused = false
        let afterReset = try await window.run()
        #expect(afterReset == "250|")
    }

    @Test func realTimeInputInterruptsSplitMessagesWithoutLosingRunningStatus() async throws {
        let window = try await Window([input])
        try await window.run(
            """
            navigator.requestMIDIAccess().then(a => {
              a.inputs.get("a").addEventListener("midimessage", e => log.push(e.data.join() + "@" + e.timeStamp));
            });
            """
        )
        window.devices.advance(by: .milliseconds(4))
        window.devices.inject([0xB3, 1, 0xF8], from: input.id)
        let interrupted = try await window.run()
        #expect(interrupted == "248@4")
        window.devices.advance(by: .milliseconds(2))
        window.devices.inject([42, 2, 0xFA, 10, 0xF1, 8, 0xF2, 21], from: input.id)
        let batch = try await window.run("log = []")
        #expect(batch == "179,1,42@6|250@6|179,2,10@6|241,8@6")
        window.devices.advance(by: .milliseconds(5))
        window.devices.inject([12, 4, 3, 0xF6, 0xC1, 9, 10], from: input.id)
        let completed = try await window.run("log = []")
        #expect(completed == "242,21,12@11|246@11|193,9@11|193,10@11")
        window.devices.inject([0xB0, 4, 0xC2, 0xF9, 3, 0xF4, 7, 0xF3, 12], from: input.id)
        let recovered = try await window.run("log = []")
        #expect(recovered == "194,3@11|243,12@11")
    }

    @Test func inputKeepsTheReceiptTimestampAcrossProviderAndEventLoopDelays() async throws {
        let window = try await Window([input])
        let listen = """
            var port, events = [];
            navigator.requestMIDIAccess().then(a => {
              port = a.inputs.get("a");
              port.onmidimessage = function(e) {
                if (!(e instanceof MIDIMessageEvent && e.isTrusted && e.type === "midimessage" &&
                    e.target === port && e.currentTarget === port && this === port &&
                    e.data instanceof Uint8Array && !e.bubbles && !e.cancelable)) log.push("bad event");
                log.push(e.data.join(), e.timeStamp, performance.now());
                events.push(e);
              };
            });
            """
        try await window.run(listen)
        window.devices.advance(by: .milliseconds(7))
        let later = try await Window(devices: window.devices)
        try await later.run(listen)
        window.devices.deliveryPaused = true
        window.devices.inject([0xB1, 7, 42], from: input.id)
        window.devices.advance(by: .milliseconds(13))
        window.devices.deliveryPaused = false
        window.devices.inject([0xD1, 60], from: input.id)
        window.devices.advance(by: .milliseconds(30))
        let first = try await window.run()
        let second = try await later.run()
        try #require(first == "177,7,42|7|50|209,60|20|50")
        #expect(second == "177,7,42|0|43|209,60|13|43")
        #expect(
            try await window.run(
                """
                const [a, b] = events;
                a.data[0] = 0;
                log = [a !== b, a.data.buffer !== b.data.buffer, a.data.join(), b.data.join()];
                """
            ) == "true|true|0,7,42|209,60"
        )
    }
}
