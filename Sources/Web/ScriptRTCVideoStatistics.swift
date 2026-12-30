import Foundation
import JavaScript
import Synchronization
import WebRTC

/// One negotiated video SSRC. Codec callbacks can run off the document thread.
final class ScriptRTCVideoStatistics: Sendable {
    let ssrc: UInt32
    let traffic = RTPVideoTraffic()
    let id = UUID().uuidString

    struct Snapshot: Sendable {
        var framesReceived: UInt64?
        var framesDecoded: UInt64 = 0
        var framesEncoded: UInt64 = 0
    }
    private let state = Mutex(Snapshot())

    init(ssrc: UInt32) { self.ssrc = ssrc }

    func snapshot() -> Snapshot { state.withLock { $0 } }

    // VP8 is depacketized into pictures. H.264 arrives one NAL unit at a
    // time and only counts once the assembler completes a picture.
    func receiveUnit(isVP8: Bool) {
        state.withLock {
            $0.framesReceived = ($0.framesReceived ?? 0) &+ (isVP8 ? 1 : 0)
        }
    }

    func receivePicture(_ unit: RTCH264AccessUnit) {
        guard unit.nalUnits.contains(where: RTPVideoTraffic.isH264Slice) else { return }
        state.withLock { $0.framesReceived = ($0.framesReceived ?? 0) &+ 1 }
    }

    func decoded() { state.withLock { $0.framesDecoded &+= 1 } }
    func encoded() { state.withLock { $0.framesEncoded &+= 1 } }
}

extension ScriptRTCPeerConnection {
    func videoStatistics(in context: JSContext) throws -> [(key: String, value: JSValue)] {
        var entries: [(key: String, value: JSValue)] = []
        let timestamp = Date().timeIntervalSince1970 * 1_000
        for transceiver in rtpState.transceivers where !transceiver.stopped && transceiver.kind == "video" {
            guard let mid = transceiver.mid else { continue }
            func entry(_ source: ScriptRTCVideoStatistics, type: String) throws -> JSObject {
                let object = try context.makeObject()
                object["id"] = .string(source.id)
                object["type"] = .string(type)
                object["kind"] = .string("video")
                object["mid"] = .string(mid)
                object["timestamp"] = .number(timestamp)
                object["ssrc"] = .number(Double(source.ssrc))
                object["transportId"] = .string("transport")
                entries.append((source.id, .object(object)))
                return object
            }
            if let source = transceiver.outboundVideo {
                let outbound = try entry(source, type: "outbound-rtp")
                outbound["framesSent"] = .number(Double(source.traffic.framesSent))
                outbound["framesEncoded"] = .number(Double(source.snapshot().framesEncoded))
            }
            if let source = transceiver.inboundVideo,
                let track = transceiver.receiver.trackObject?.hostState as? ScriptMediaTrack
            {
                let snapshot = source.snapshot()
                // The first packet can arrive before it completes a picture.
                guard let bytes = source.traffic.bytesReceived else { continue }
                let inbound = try entry(source, type: "inbound-rtp")
                inbound["trackIdentifier"] = .string(track.id)
                inbound["bytesReceived"] = .number(Double(bytes))
                inbound["framesReceived"] = .number(Double(snapshot.framesReceived ?? 0))
                inbound["framesDecoded"] = .number(Double(snapshot.framesDecoded))
            }
        }
        return entries
    }
}
