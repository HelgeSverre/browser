import JavaScript
import Testing

@testable import Web

extension MIDIAccessTests {
    @Test func validationIsAtomicAndClearingOneClientPreservesAnotherClientsCopy() async throws {
        let dest = MIDIEndpoint(id: "out", direction: .output)
        let w = try await Window([dest])
        let result = try await w.run(
            """
            var a, b;
            Promise.all([navigator.requestMIDIAccess(), navigator.requestMIDIAccess({sysex:true})]).then(([x,y])=>{
              a = x.outputs.get('out'); b = y.outputs.get('out');
              for (const bad of [[0xF8,0xC0,1,2], [0xF8,0xF4], [0xF8,0xFD], [0xB0,1], [0xF0,0x7D,1,0xF7]]) {
                try { a.send(bad); log.push("accepted"); } catch(e) { log.push(e.name); }
              }
              const data = new Uint8Array([0xC5,2,0xD1,3,0xF2,4,0xFC,5,0xF6]);
              b.send(data, performance.now()+10);
              data.fill(0);
              a.send([0xF8], performance.now()+10);
              a.clear();
            });
            """
        )
        #expect(result == "TypeError|TypeError|TypeError|TypeError|NotAllowedError")
        #expect(w.devices.output.isEmpty)
        w.devices.advance(by: .milliseconds(11))
        #expect(w.devices.output.map(\.bytes) == [[0xC5, 2, 0xD1, 3, 0xF2, 4, 0xFC, 5, 0xF6]])
    }

    @Test func implicitOpenPreservesDeadlineOrderWhenTheReplyIsLate() async throws {
        let w = try await Window([MIDIEndpoint(id: "out", direction: .output)])
        try await w.run("var port; navigator.requestMIDIAccess().then(a => port = a.outputs.get('out'))")
        w.devices.deliveryPaused = true
        try await w.run(
            """
            port.send([0xC0,3], 20);
            port.send([0xC0,1], 10);
            port.send([0xC0,2], 10);
            """
        )
        w.devices.advance(by: .milliseconds(30))
        w.devices.deliveryPaused = false
        try await w.run()
        #expect(w.devices.output.map(\.bytes) == [[192, 1], [192, 2], [192, 3]])
        try await w.run(
            """
            port.send([0xF8], -5); port.send([0xFA], 0);
            port.send([0xFC], 40); port.close();
            """
        )
        w.devices.advance(by: .milliseconds(20))
        #expect(w.devices.output.map(\.bytes).suffix(2) == [[248], [250]])
    }
}
