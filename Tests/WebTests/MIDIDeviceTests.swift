import Synchronization
import Testing

@testable import Web

struct MIDIDeviceTests {
    @Test func discoveryDistinguishesAnEmptySystemFromInitializationFailure() {
        let devices = TestMIDIDevices()
        let client = MIDIDeviceClient(devices)
        #expect(client.take() == .endpoints([]))

        devices.initializationError = .initializationFailed
        let failed = MIDIDeviceClient(devices)
        #expect(failed.take() == .failed(.initializationFailed))
    }

    @Test func hotPlugPreservesIdentityAndReportsEachTransitionBeforeTheNextTurn() {
        let input = MIDIEndpoint(id: "a", direction: .input)
        let cable = MIDIEndpoint(id: "b", direction: .output, kind: .virtualCable)
        let synth = MIDIEndpoint(id: "c", direction: .output, kind: .softwareSynthesizer, name: "Synth")
        let devices = TestMIDIDevices([input, cable, synth])
        let client = MIDIDeviceClient(devices)
        devices.endpoints = [cable, synth]
        client.session.open(input.id)
        devices.endpoints = [cable, synth, input]
        #expect(client.take() == .endpoints([input, cable, synth]))
        #expect(client.take() == .endpoints([cable, synth]))
        #expect(client.take() == .openFailed(input.id, .disconnected))
        #expect(client.take() == .endpoints([cable, synth, input]))
        #expect(client.take() == nil)
    }

    @Test func inputRequiresAnOpenPortAndPreservesReceiptTimesAndOrder() {
        let input = MIDIEndpoint(id: "a", direction: .input)
        let devices = TestMIDIDevices([input])
        let client = MIDIDeviceClient(devices)
        #expect(client.take() == .endpoints([input]))

        devices.busy = [input.id]
        client.session.open(input.id)
        #expect(client.take() == .openFailed(input.id, .busy))
        devices.inject([0xf8], from: input.id)
        devices.busy = []
        client.session.open(input.id)
        #expect(client.take() == .opened(input.id))

        let start = devices.now
        devices.inject([0xb0, 7], from: input.id)
        devices.advance(by: .milliseconds(2))
        devices.inject([0xf8], from: input.id)
        devices.inject([64], from: input.id)
        devices.advance(by: .seconds(1))
        #expect(client.take(before: start) == .input(input.id, bytes: [0xb0, 7], received: start))
        #expect(client.take(before: start) == nil)
        let later = start + .milliseconds(2)
        #expect(client.take() == .input(input.id, bytes: [0xf8], received: later))
        #expect(client.take() == .input(input.id, bytes: [64], received: later))

        client.session.close(input.id)
        devices.inject([0xf8], from: input.id)
        #expect(client.take() == .closed(input.id))
        #expect(client.take() == nil)
    }

    @Test func outputFollowsDeadlinesAndCancellationIsLocalToTheClientAndPort() {
        let a = MIDIEndpoint(id: "a", direction: .output)
        let b = MIDIEndpoint(id: "b", direction: .output)
        let devices = TestMIDIDevices([a, b])
        let first = MIDIDeviceClient(devices)
        let second = MIDIDeviceClient(devices)
        first.session.open(a.id)
        first.session.open(b.id)
        second.session.open(a.id)
        let start = devices.now
        let early = start + .milliseconds(10)
        let late = start + .milliseconds(20)
        first.session.send([0xfa], to: a.id, at: early)
        first.session.send([0xfb], to: b.id, at: early)
        second.session.send([0xf8], to: a.id, at: late)
        second.session.send([0xfc], to: a.id, at: early)
        second.session.send([0xfe], to: a.id, at: early)
        first.session.clear(a.id)
        #expect(devices.output.isEmpty)
        devices.advance(by: .milliseconds(10))
        #expect(
            devices.output == [
                .init(port: b.id, bytes: [0xfb], time: early),
                .init(port: a.id, bytes: [0xfc], time: early),
                .init(port: a.id, bytes: [0xfe], time: early),
            ]
        )

        let sent = devices.output
        first.session.send([0xfa], to: a.id, at: start)
        first.session.send([0xfb], to: a.id, at: late)
        first.close()
        first.session.send([0xfa], to: a.id, at: start)
        devices.advance(by: .milliseconds(30))
        #expect(
            devices.output == sent + [
                .init(port: a.id, bytes: [0xfa], time: early),
                .init(port: a.id, bytes: [0xf8], time: late),
            ]
        )
    }

    @Test func closingDropsQueuedAndInFlightRepliesWithoutInterruptingAnotherListener() {
        let input = MIDIEndpoint(id: "a", direction: .input)
        let devices = TestMIDIDevices([input])
        let wakes = Mutex(false)
        let first = MIDIDeviceClient(devices) { wakes.withLock { $0 = true } }
        let second = MIDIDeviceClient(devices)
        second.session.open(input.id)
        #expect(wakes.withLock { $0 })
        #expect(second.take() == .endpoints([input]))
        #expect(second.take() == .opened(input.id))

        devices.deliveryPaused = true
        wakes.withLock { $0 = false }
        first.session.open(input.id)
        let start = devices.now
        devices.inject([0xf8], from: input.id)
        devices.endpoints = []
        devices.advance(by: .milliseconds(20))
        first.close()
        devices.deliveryPaused = false

        #expect(!wakes.withLock { $0 })
        #expect(first.take() == nil)
        #expect(second.nextDeadline == devices.now)
        #expect(second.take() == .input(input.id, bytes: [0xf8], received: start))
        #expect(second.take() == .endpoints([]))
    }
}
