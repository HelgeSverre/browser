import assert from "node:assert/strict";
import test from "node:test";
import { videoRtpCounters } from "./rtc-stats.mjs";

const inbound = { type: "inbound-rtp", kind: "video" };
function read(peer) {
    return videoRtpCounters(peer, inbound.type, ["framesDecoded", "bytesReceived"]);
}

test("absent, failed and unrelated reports leave video counts unknown", async () => {
    const missing = { framesDecoded: null, bytesReceived: null };
    assert.deepEqual(await read({}), missing);
    assert.deepEqual(await read({ getStats: async () => { throw Error("unavailable"); } }), missing);
    assert.deepEqual(await read({ getStats: async () => [
        { ...inbound, kind: "audio", bytesReceived: 40 },
        { ...inbound, type: "outbound-rtp", framesDecoded: 10 },
    ] }), missing);
});

test("only complete video counters are summed, including real zeros", async () => {
    const rows = new Map([
        ["one", { ...inbound, framesDecoded: 0, bytesReceived: 12 }],
        ["two", { ...inbound, framesDecoded: 0, bytesReceived: 30 }],
    ]);
    const peer = { getStats: async () => rows };
    assert.deepEqual(await read(peer), { framesDecoded: 0, bytesReceived: 42 });
    rows.set("two", { ...inbound, bytesReceived: 30 });
    assert.deepEqual(await read(peer), { framesDecoded: null, bytesReceived: 42 });
    rows.set("one", { ...inbound, framesDecoded: 2, bytesReceived: NaN });
    assert.deepEqual(await read(peer), { framesDecoded: null, bytesReceived: null });
});
