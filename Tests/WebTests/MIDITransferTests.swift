import Foundation
import JavaScript
import Testing

@testable import Web

extension MIDIAccessTests {
    private func wait(_ window: Window, for suffix: String) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(5)
        var result = ""
        repeat {
            window.devices.advance(by: max(.zero, window.devices.now.duration(to: .now)))
            result = try await window.run()
            if result.hasSuffix(suffix) { return result }
            try await Task.sleep(for: .milliseconds(5))
        } while .now < deadline
        Issue.record("Expected \(suffix), got \(result)")
        return result
    }

    @Test func transfersPendingOperationsButNotListenersOrSenderPromises() async throws {
        let w = try await Window([input, MIDIEndpoint(id: "b", direction: .output)])
        let result = try await w.run(
            """
            var a, i, o;
            navigator.requestMIDIAccess().then(x=>{
              a=x; i=x.inputs.get("a"); o=x.outputs.get("b");
              i.onmidimessage = () => log.push("sender");
              for(const f of [()=>structuredClone(a), ()=>structuredClone(a,{transfer:[a,a]}),
                  ()=>structuredClone([a,()=>0],{transfer:[a]})]) {
                try { f(); } catch(e) { log.push(e.name); }
              }
              log.push(a.inputs.size);
            })
            """
        )
        #expect(result == "DataCloneError|DataCloneError|DataCloneError|1")
        w.devices.inject([0xB1, 7], from: "a")
        try await w.run()
        w.devices.deliveryPaused = true
        try await w.run(
            """
            log=[];
            o.open().catch(e=>log.push(e.name));
            o.send([192,4],performance.now()+100);
            """
        )
        w.devices.inject([34], from: "a")
        let detached = try await w.run(
            """
            var x = structuredClone(a,{transfer:[a]});
            x.inputs.get('a').onmidimessage = e=>log.push([...e.data]);
            try {structuredClone(a,{transfer:[a]})} catch(e) {log.push(e.name)}
            try {o.send([248])} catch(e) {log.push(e.name)}
            try {o.clear()} catch(e) {log.push(e.name)}
            log.push(a.inputs.size,i.state,o.connection,x.outputs.get('b')!==o);
            """
        )
        #expect(
            detached == "DataCloneError|NotAllowedError|NotAllowedError|0|disconnected|closed|true|AbortError"
        )
        w.devices.deliveryPaused = false
        #expect(try await w.run("log=[]") == "177,7,34")
        w.devices.advance(by: .milliseconds(101))
        #expect(w.devices.output.map(\.bytes) == [[192, 4]])
        #expect(w.devices.activeSessions == 1)
    }

    @Test func transferFromInsideAListenerKeepsTheRestOfThePacket() async throws {
        let w = try await Window([input])
        try await w.run(
            """
            var next;
            navigator.requestMIDIAccess().then(a=>{
              a.inputs.get("a").onmidimessage=e=>{
                log.push("old",e.data[1]);
                next=structuredClone(a,{transfer:[a]});
                next.inputs.get("a").onmidimessage=e=>log.push("new",e.data[1]);
              };
            });
            """
        )
        w.devices.inject([192, 1, 192, 2], from: "a")
        w.devices.inject([192, 3], from: "a")
        #expect(try await w.run() == "old|1|new|2|new|3")
    }

    @Test func unrelatedDocumentCannotRedeemTheCapability() async throws {
        let w = try await Window([input])
        let other = try await Window([], grant: false)
        try await w.run("var access; navigator.requestMIDIAccess().then(a=>access=a)")
        let result = try #require(try w.page.scripts?.context.evaluate("access"))
        let source = try ScriptMIDI.Access.require(result)
        let prepared = try source.prepareTransfer()
        let transfer = try #require(prepared.payload as? ScriptMIDI.Transfer)
        let destination = try #require(other.page.scripts?.midi)
        #expect(throws: JSStructuredCloneError.self) { try destination.receive(transfer) }
        #expect(other.devices.discoveries == 0)
        #expect(try await w.run("log.push(access.inputs.size)") == "1")
    }

    @Test func workerOwnsSessionUsesItsClockAndCanReturnAccess() async throws {
        let w = try await Window([input, MIDIEndpoint(id: "b", direction: .output)])
        try await w.run(
            """
            var back, worker = new Worker(URL.createObjectURL(new Blob([`
              onmessage = ({data:a})=>{
                self.a=a;
                const i=a.inputs.get("a"), o=a.outputs.get("b");
                postMessage([a instanceof MIDIAccess,i instanceof MIDIInput,o instanceof MIDIOutput,
                             a.sysexEnabled, typeof navigator.requestMIDIAccess].join(","));
                try { o.send([240,1,247]) } catch(e) { postMessage(e.name) }
                i.onmidimessage=e=>{
                  const due = performance.now()+300;
                  o.send([192,9],due);
                  postMessage([e instanceof MIDIMessageEvent, ...e.data,
                    performance.timeOrigin+e.timeStamp,performance.timeOrigin+due].join(","));
                  postMessage(a,[a]);
                };
                i.open().then(()=>postMessage("ready"));
              }
            `],{type:"text/javascript"})));
            worker.onmessage=e=>{
              if(typeof e.data==="string") log.push(e.data);
              else { back=e.data; log.push(back instanceof MIDIAccess,back.inputs.get("a").onmidimessage===null,"back") }
            };
            worker.onerror=()=>log.push("error");
            worker.onmessageerror=()=>log.push("messageerror");
            navigator.requestMIDIAccess().then(a=>{worker.postMessage(a,[a]);log.push(a.inputs.size)});
            """
        )
        #expect(try await wait(w, for: "ready") == "0|true,true,true,false,undefined|NotAllowedError|ready")
        let clock = try #require(w.page.scripts?.events.clock)
        w.devices.advance(by: .milliseconds(5))
        let received = clock.timeOrigin + clock.currentTime
        w.devices.inject([0xC1, 88], from: "a")
        let result = try await wait(w, for: "back")
        #expect(result.hasSuffix("|true|true|back"))
        let values = try #require(result.split(separator: "|").first(where: { $0.hasPrefix("true,193,88,") }))
        let times = values.split(separator: ",").compactMap { Double($0) }
        try #require(times.count == 4)
        #expect(times[2] == received)
        w.devices.advance(by: .seconds(1))
        let sent = try #require(w.devices.output.first)
        #expect(w.devices.output.count == 1 && sent.bytes == [192, 9])
        #expect(abs(clock.timestamp(at: sent.time) + clock.timeOrigin - times[3]) <= 1)
        #expect(w.devices.discoveries == 1)
    }

    @Test(arguments: ["revoke", "terminate", "navigate"])
    func workerTeardownCancelsOnlyOwnedSends(_ action: String) async throws {
        let w = try await Window([MIDIEndpoint(id: "b", direction: .output)])
        w.host.set(.granted, for: w.ordinary)
        try await w.run(
            """
            var keep, worker=new Worker(URL.createObjectURL(new Blob([`
              onmessage=async ({data:a})=>{
                self.a=a;
                const o=await a.outputs.get('b').open();
                o.onstatechange=()=>postMessage(o.state);
                o.send([192,1], performance.now()+10000);
                postMessage("ready");
              }
            `],{type:"text/javascript"})));
            worker.onmessage=e=>log.push(e.data);
            Promise.all([navigator.requestMIDIAccess(),navigator.requestMIDIAccess({sysex:true})]).then(([x,y])=>{
              keep=x;
              x.outputs.get("b").send([192,2],performance.now()+10000);
              worker.postMessage(y,[y]);
            });
            """
        )
        #expect(try await wait(w, for: "ready") == "ready")
        if action == "navigate" {
            w.page.close()
            #expect(w.devices.activeSessions == 0)
        } else {
            if action == "revoke" {
                w.host.set(.denied, for: w.exclusive)
                #expect(try await wait(w, for: "disconnected") == "ready|disconnected")
            } else {
                try await w.run("worker.terminate()")
                let limit = ContinuousClock.now + .seconds(5)
                while w.devices.activeSessions > 1 && .now < limit {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            #expect(w.devices.activeSessions == 1)
        }
        w.devices.advance(by: .seconds(20))
        #expect(w.devices.output.map(\.bytes) == (action == "navigate" ? [] : [[192, 2]]))
    }
}
