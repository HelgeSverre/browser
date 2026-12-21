import Foundation
import JavaScript

extension ScriptRTCPeerConnection {
    /// Builds the decoded-audio portion of the inbound RTP statistics report.
    ///
    /// The media decoder updates each track's accumulator without consulting
    /// JavaScript, while `getStats()` snapshots it on the document side.
    func audioInboundStatistics(in context: JSContext) throws -> [(key: String, value: JSValue)] {
        var entries: [(key: String, value: JSValue)] = []
        let timestamp = Date().timeIntervalSince1970 * 1_000
        for transceiver in rtpState.transceivers {
            guard
                let source = transceiver.receiver.audioStatistics,
                let mid = transceiver.mid,
                let track = transceiver.receiver.trackObject?.hostState as? ScriptMediaTrack
            else { continue }

            let statistics = source.counters.snapshot()
            guard statistics.totalSamplesReceived > 0 else { continue }
            let identifier = "inbound-rtp-audio-\(mid)-\(source.ssrc)"
            let entry = try context.makeObject()
            entry["id"] = .string(identifier)
            entry["type"] = .string("inbound-rtp")
            entry["kind"] = .string("audio")
            entry["mid"] = .string(mid)
            entry["timestamp"] = .number(timestamp)
            entry["ssrc"] = .number(Double(source.ssrc))
            entry["trackIdentifier"] = .string(track.id)
            entry["transportId"] = .string("transport")
            entry["totalAudioEnergy"] = .number(statistics.totalAudioEnergy)
            entry["totalSamplesDuration"] = .number(statistics.totalSamplesDuration)
            entry["totalSamplesReceived"] = .number(Double(statistics.totalSamplesReceived))
            entries.append((identifier, .object(entry)))
        }
        return entries
    }
}
