// Embedded into a page by the driver. Keep both timer workloads on the same callback.
export async function busyTimers(withAudio) {
    const ctx = withAudio ? new AudioContext({ sinkId: { type: "none" } }) : null;
    let analyser, bins;
    if (ctx) {
        const osc = ctx.createOscillator();
        osc.type = "sawtooth";
        osc.frequency.value = 180;
        const filter = ctx.createBiquadFilter();
        filter.type = "lowpass";
        filter.frequency.value = 1200;
        analyser = ctx.createAnalyser();
        analyser.fftSize = 2048;
        bins = new Uint8Array(analyser.frequencyBinCount);
        const mute = ctx.createGain();
        mute.gain.value = 0;
        // Measure the signal before muting, even if the engine ignores the sink option.
        osc.connect(filter);
        filter.connect(analyser);
        analyser.connect(mute);
        mute.connect(ctx.destination);
        osc.start();
        await Promise.race([ctx.resume(), new Promise((resolve) => setTimeout(resolve, 1000))]);
        if (ctx.state !== "running") {
            const state = ctx.state;
            await Promise.race([ctx.close(), new Promise((resolve) => setTimeout(resolve, 500))]);
            return { state, skipped: true };
        }
    }

    const targetMs = 16;
    const durationMs = 3000;
    const t0Wall = performance.now();
    const t0Audio = ctx?.currentTime;
    let midpointMs = null;
    let prev = t0Wall;
    const deltas = [];
    let missed = 0;
    let analyserReads = 0;
    let sink = 0;
    let tick = 0;
    await new Promise((resolve) => {
        const id = setInterval(() => {
            const now = performance.now();
            const dt = now - prev;
            prev = now;
            deltas.push(dt);
            if (dt > targetMs * 1.5) missed++;
            if (ctx && midpointMs === null && now - t0Wall >= durationMs / 2) {
                midpointMs = (ctx.currentTime - t0Audio) * 1000;
            }
            // Busy JS burst every third tick, including the no-audio control.
            if (tick % 3 === 0) {
                const spinEnd = performance.now() + 12;
                let x = tick;
                while (performance.now() < spinEnd) {
                    x = (Math.imul(x, 1103515245) + 12345) >>> 0;
                }
                sink ^= x;
            }
            if (analyser) {
                analyser.getByteFrequencyData(bins);
                analyserReads++;
            }
            tick++;
            if (now - t0Wall >= durationMs) {
                clearInterval(id);
                resolve();
            }
        }, targetMs);
    });
    const wallMs = performance.now() - t0Wall;
    const audioMs = ctx && (ctx.currentTime - t0Audio) * 1000;
    const sorted = deltas.slice().sort((a, b) => a - b);
    const jitter = (p) => Math.max(0, sorted[Math.floor(sorted.length * p)] - targetMs);
    const result = {
        wallMs: +wallMs.toFixed(1),
        ticks: deltas.length,
        missed,
        jitterP50Ms: +jitter(0.5).toFixed(2),
        jitterP95Ms: +jitter(0.95).toFixed(2),
        maxDeltaMs: +sorted[sorted.length - 1].toFixed(2),
        analyserReads,
        sink,
    };
    if (ctx) {
        result.state = ctx.state;
        result.audioMs = +audioMs.toFixed(1);
        result.midpointMs = midpointMs === null ? null : +midpointMs.toFixed(1);
        result.driftMs = +(wallMs - audioMs).toFixed(1);
        result.signalPeak = Math.max(...bins);
        await Promise.race([ctx.close(), new Promise((resolve) => setTimeout(resolve, 500))]);
    }
    return result;
}

// Keep the measured values in JSON. The driver excludes errored rounds from medians.
export function checkedPlayback(sample) {
    const value = sample.value;
    if (value?.state !== "running") {
        return { ...sample, error: "AudioContext was not running" };
    }
    if (!(value.midpointMs > 0 && value.audioMs > value.midpointMs)) {
        return { ...sample, error: "Audio clock did not advance in both halves of the run" };
    }
    if (!(value.signalPeak > 0)) {
        return { ...sample, error: "Analyser detected no signal" };
    }
    return sample;
}
