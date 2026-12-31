import assert from "node:assert/strict";
import test from "node:test";
import { checkedPlayback } from "./live-audio.mjs";

const live = { state: "running", midpointMs: 1480, audioMs: 2998, signalPeak: 224, missed: 1 };

test("a running context must advance on both sides of the midpoint", () => {
    const sample = { value: live, cpuMs: 800 };
    assert.deepEqual(checkedPlayback(sample), sample);
    for (const [midpointMs, audioMs] of [[0, 0], [0, 1500], [5.3, 5.3], [1500, 1500], [null, 3000]]) {
        const row = { ...sample, value: { ...live, midpointMs, audioMs } };
        const { error, ...retained } = checkedPlayback(row);
        assert.match(error, /clock/);
        assert.deepEqual(retained, row);
    }
});

test("a suspended context or silent analyser cannot establish active playback", () => {
    assert.match(checkedPlayback({ value: { state: "suspended", skipped: true } }).error, /running/);
    assert.match(checkedPlayback({ value: { ...live, signalPeak: 0 } }).error, /signal/);
});
