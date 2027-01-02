import CoreMIDI
import Foundation
import Synchronization
import Testing

@testable import Web

/// Explicit opt-in only. A distinct client creates our endpoints and no other port is opened.
@MainActor struct CoreMIDITests {
    private final class Monitor: Sendable {
        let words = Mutex<[UInt32]>([])
        func receive(_ list: UnsafePointer<MIDIEventList>) {
            MIDIUniversalPackets.copy(list) { _, packet in words.withLock { $0 += packet } }
        }
    }

    private func next(
        _ client: MIDIDeviceClient,
        line: Int = #line,
        matching predicate: (MIDIDeviceEvent) -> Bool
    ) async throws
        -> MIDIDeviceEvent
    {
        let limit = ContinuousClock.now + .seconds(5)
        while .now < limit {
            if let event = client.take() {
                if predicate(event) { return event }
            } else {
                // The CLI test host has no AppKit event loop for setup notifications.
                CFRunLoopRunInMode(.defaultMode, 0.001, true)
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        struct Timeout: Error { let expectedEventAtLine: Int }
        throw Timeout(expectedEventAtLine: line)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BROWSER_TEST_COREMIDI"] == "1"))
    func virtualTransport() async throws {
        var owner: MIDIClientRef = 0
        let name = UUID().uuidString
        try #require(MIDIClientCreateWithBlock(name as CFString, &owner, nil) == noErr)
        defer { MIDIClientDispose(owner) }
        var source: MIDIEndpointRef = 0
        var destination: MIDIEndpointRef = 0
        let monitor = Monitor()
        let first = MIDIDeviceClient(CoreMIDIDevices())
        let second = MIDIDeviceClient(CoreMIDIDevices())
        defer {
            first.close()
            second.close()
            if source != 0 { MIDIEndpointDispose(source) }
            if destination != 0 { MIDIEndpointDispose(destination) }
        }
        _ = try await next(first) {
            if case .endpoints = $0 { return true }
            return false
        }
        try #require(MIDISourceCreateWithProtocol(owner, "\(name) in" as CFString, ._1_0, &source) == noErr)
        try #require(
            MIDIDestinationCreateWithProtocol(owner, "\(name) out" as CFString, ._1_0, &destination) {
                @Sendable
                list,
                _ in
                monitor.receive(list)
            } == noErr
        )
        func ports(_ event: MIDIDeviceEvent) -> [MIDIEndpoint] {
            guard case .endpoints(let list) = event else { return [] }
            return list.filter { $0.name == "\(name) in" || $0.name == "\(name) out" }
        }
        let pair = ports(try await next(first) { ports($0).count == 2 })
        let input = try #require(pair.first { $0.direction == .input })
        let output = try #require(pair.first { $0.direction == .output })
        #expect(input.kind == .virtualCable && output.kind == .virtualCable)
        _ = try await next(second) { ports($0) == pair }
        for client in [first, second] {
            client.session.open(output.id)
            _ = try await next(client) { $0 == .opened(output.id) }
        }
        first.session.open(input.id)
        _ = try await next(first) { $0 == .opened(input.id) }
        let sample = MIDIHostClock()
        let stamp = sample.timestamp(for: sample.instant - .milliseconds(10))
        func publish(_ words: [UInt32]) throws {
            try #require(MIDIUniversalPackets.write(words, at: stamp) { MIDIReceivedEventList(source, $0) })
        }
        try publish([0x20B2_0701, 0x3012_7D01, 0])
        try publish([0x3031_0200, 0])
        var bytes: [UInt8] = []
        while bytes.count < 8 {
            let event = try await next(first) {
                if case .input = $0 { return true }
                return false
            }
            guard case .input(let id, let data, let received) = event else { return }
            #expect(id == input.id)
            let delta = sample.instant(for: stamp).duration(to: received)
            #expect(delta > .milliseconds(-2) && delta < .milliseconds(2))
            bytes += data
        }
        #expect(bytes == [178, 7, 1, 240, 125, 1, 2, 247])
        let due = ContinuousClock.now + .milliseconds(120)
        first.session.send([192, 1], to: output.id, at: due)
        second.session.send([192, 2], to: output.id, at: due)
        second.session.send([192, 3], to: output.id, at: due)
        first.session.clear(output.id)
        second.session.send([240, 125, 1, 2, 3, 4, 5, 6, 247], to: output.id, at: .now)
        try await Task.sleep(until: due + .milliseconds(150), clock: .continuous)
        #expect(
            monitor.words.withLock { $0 } == [
                0x3016_7D01, 0x0203_0405, 0x3031_0600, 0, 0x20C0_0200, 0x20C0_0300,
            ]
        )
        for _ in 0..<16 { try publish([0x20B2_0702]) }
        first.close()
        try #require(MIDIEndpointDispose(source) == noErr)
        source = 0
        try #require(MIDIEndpointDispose(destination) == noErr)
        destination = 0
        _ = try await next(second) { event in
            if case .endpoints = event { return ports(event).isEmpty }
            return false
        }
        #expect(first.take() == nil)
    }
}
