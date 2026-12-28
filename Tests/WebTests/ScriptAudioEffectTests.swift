import Foundation
import Networking
import Testing

@testable import Web

/// Expected values follow from the formulas of the Web Audio standard.
extension ScriptWebAudioTests {
    /// Renders the graph that a script function builds and offers short helpers.
    private func render(_ script: String) async throws -> String {
        try await run(
            """
            const rate = 48000;
            const round = (value, digits = 4) => {
              const number = Number(value).toFixed(digits);
              return Number(number) === 0 ? (0).toFixed(digits) : number;
            };
            const failure = body => { try { body(); return 'none'; } catch (error) { return error.name; } };
            const constant = (context, value = 1, channels = 1, length = context.length) => {
              const source = context.createBufferSource();
              source.buffer = context.createBuffer(channels, length, rate);
              for (let channel = 0; channel < channels; channel++)
                source.buffer.getChannelData(channel).fill(value);
              source.start();
              return source;
            };
            const impulse = context => constant(context, 1, 1, 1);
            const offline = async (channels, length, build) => {
              const context = new OfflineAudioContext(channels, length, rate);
              build(context).connect(context.destination);
              const buffer = await context.startRendering();
              return Array.from({ length: channels }, (_, channel) => buffer.getChannelData(channel));
            };
            \(script)
            """
        )
    }

    @Test func compressorDelaysAndReducesLoudInput() async throws {
        let title = try await render(
            """
            let node;
            const play = level => offline(1, 25600, context =>
              constant(context, level).connect(node = new DynamicsCompressorNode(context)));
            const [loud] = await play(1);
            const reduction = node.reduction;
            const [quiet] = await play(0.01);
            const context = new OfflineAudioContext(1, 128, rate);
            document.title = [loud[287], loud[288] > 0, round(loud.at(-1), 3), round(reduction, 2),
              round(quiet.at(-1) / 0.01, 3), node.threshold.value, node.knee.value, node.ratio.value,
              round(node.attack.value, 3), node.release.value,
              failure(() => { node.threshold.automationRate = 'a-rate'; }),
              failure(() => { node.channelCount = 3; }), failure(() => { node.channelCountMode = 'max'; }),
              failure(() => new DynamicsCompressorNode(context, { channelCount: 3 }))].join('|');
            """
        )
        // Full scale lies 24 dB above the threshold, within the knee of 30 dB. It is
        // reduced by 11/12 * 24² / 60 = 8.8 dB and raised again by 60 % of that.
        let levels = "0|true|\(rounded(pow(10, -3.52 / 20)))|-8.80|\(rounded(pow(10, 5.28 / 20)))"
        #expect(
            title == levels + "|-24|30|12|0.003|0.25|InvalidStateError|"
                + "NotSupportedError|NotSupportedError|NotSupportedError"
        )
    }

    private func rounded(_ value: Double) -> String { String(format: "%.3f", value) }

    @Test func biquadResponsesMatchTheirShapesAndTheirAudio() async throws {
        let title = try await render(
            """
            const context = new OfflineAudioContext(1, 128, rate);
            const respond = (options, frequency) => {
              const magnitude = new Float32Array(1);
              const node = new BiquadFilterNode(context, { frequency: 3000, ...options });
              node.getFrequencyResponse(Float32Array.of(frequency), magnitude, new Float32Array(1));
              return magnitude[0];
            };
            const levels = [
              respond({ type: 'lowpass', Q: 6 }, 3000), respond({ type: 'highpass', Q: 6 }, 3000),
              respond({ type: 'bandpass', Q: 2 }, 3000), respond({ type: 'notch' }, 3000),
              respond({ type: 'allpass' }, 5000), respond({ type: 'peaking', gain: 6 }, 3000),
              respond({ type: 'lowshelf', gain: 6 }, 0), respond({ type: 'highshelf', gain: 6 }, 24000),
              respond({ type: 'highshelf', gain: 6 }, 6000),
              respond({ type: 'lowpass', frequency: 1500, detune: 1200, Q: 6 }, 3000),
            ].map(level => round(level, 3));

            const errors = [];
            for (const type of ['lowpass', 'highpass', 'bandpass', 'notch', 'allpass', 'peaking',
                                'lowshelf', 'highshelf']) {
              let node;
              const [output] = await offline(1, 4096, context => impulse(context)
                .connect(node = new BiquadFilterNode(context, { type, frequency: 3000, gain: 6 })));
              const frequency = 2000, magnitude = new Float32Array(1), phase = new Float32Array(1);
              node.getFrequencyResponse(Float32Array.of(frequency), magnitude, phase);
              let real = 0, imaginary = 0;
              output.forEach((sample, frame) => {
                real += sample * Math.cos(2 * Math.PI * frequency * frame / rate);
                imaginary -= sample * Math.sin(2 * Math.PI * frequency * frame / rate);
              });
              if (Math.hypot(real - magnitude[0] * Math.cos(phase[0]),
                             imaginary - magnitude[0] * Math.sin(phase[0])) > 1e-4) errors.push(type);
            }
            const node = context.createBiquadFilter();
            const short = new Float32Array(1), long = new Float32Array(2);
            const outside = [respond({}, -1), respond({}, 24001)];
            node.type = 'other';
            document.title = [...levels, ...outside, errors.join(), node.type, node.frequency.value,
              failure(() => node.getFrequencyResponse(short, short, long)),
              failure(() => node.getFrequencyResponse(short, short))].join('|');
            """
        )
        #expect(
            title == "1.995|1.995|1.000|0.000|1.000|1.995|1.995|1.995|1.922|1.995|"
                + "NaN|NaN||lowpass|350|InvalidAccessError|TypeError"
        )
    }

    @Test func recursiveFilterRingsAfterItsInputEnds() async throws {
        let title = try await render(
            """
            const [output] = await offline(1, 256, context =>
              impulse(context).connect(context.createIIRFilter([2], [2, -1.9])));
            const context = new OfflineAudioContext(1, 128, rate);
            document.title = [output[0], round(output[1]), round(output[200] / output[199]),
              failure(() => context.createIIRFilter([], [1])),
              failure(() => context.createIIRFilter([1], new Array(21).fill(1))),
              failure(() => context.createIIRFilter([0], [1])),
              failure(() => context.createIIRFilter([1], [0, 1])),
              failure(() => new IIRFilterNode(context, { feedback: [1] })),
              new IIRFilterNode(context, { feedforward: [1], feedback: [1] }) instanceof AudioNode].join('|');
            """
        )
        #expect(
            title == "1|0.9500|0.9500|NotSupportedError|NotSupportedError|"
                + "InvalidStateError|InvalidStateError|TypeError|true"
        )
    }

    @Test func automatedLowpassTracksFrequencyAcrossChannels() async throws {
        let title = try await render(
            """
            const renderLowpass = async (channels, automate) => offline(channels, 256, context => {
              const filter = new BiquadFilterNode(context, { frequency: 1200, Q: 4 });
              automate(filter.frequency);
              return constant(context, 1, channels).connect(filter);
            });
            const [steady] = await renderLowpass(1, () => {});
            const [swept] = await renderLowpass(1, frequency =>
              frequency.linearRampToValueAtTime(3000, 256 / rate));
            const boundaries = await renderLowpass(2, frequency => {
              frequency.setValueAtTime(0, 0);
              frequency.setValueAtTime(0, 64 / rate);
              frequency.setValueAtTime(24000, 128 / rate);
            });
            document.title = [Math.abs(steady[0] - swept[0]) < 1e-7,
              Math.abs(steady[128] - swept[128]) > 1e-7,
              boundaries[0].slice(0, 64).every(value => value === 0),
              boundaries[0].every(Number.isFinite) && boundaries[0][255] > 0.99 &&
                boundaries[0].every((value, index) => value === boundaries[1][index])].join('|');
            """
        )
        #expect(title == "true|true|true|true")
    }

    @Test func automatedLowpassKeepsHistoryWhenItsFrequencySteps() async throws {
        let title = try await render(
            """
            const [output] = await offline(1, 256, context => {
              const filter = new BiquadFilterNode(context, { frequency: 400, Q: 4 });
              filter.frequency.setValueAtTime(3200, 128 / rate);
              return constant(context).connect(filter);
            });
            let firstInput = 0, secondInput = 0, firstOutput = 0, secondOutput = 0;
            const reference = [];
            for (let frame = 0; frame < 256; frame++) {
              const cutoff = frame < 128 ? 400 : 3200;
              const angle = 2 * Math.PI * cutoff / rate;
              const cosine = Math.cos(angle);
              const resonance = Math.sin(angle) / (2 * Math.pow(10, 4 / 20));
              const scale = 1 + resonance;
              const b0 = (1 - cosine) / 2 / scale;
              const b1 = (1 - cosine) / scale;
              const b2 = b0;
              const a1 = -2 * cosine / scale;
              const a2 = (1 - resonance) / scale;
              const next = b0 + b1 * firstInput + b2 * secondInput
                - a1 * firstOutput - a2 * secondOutput;
              secondInput = firstInput;
              firstInput = 1;
              secondOutput = firstOutput;
              firstOutput = next;
              reference.push(next);
            }
            document.title = [127, 128, 129, 255].every(frame =>
              Math.abs(output[frame] - reference[frame]) < 1e-6);
            """
        )
        #expect(title == "true")
    }

    @Test func kRateAutomationHoldsEachQuantumValue() async throws {
        let title = try await render(
            """
            const renderOscillator = async rateMode => {
              const [output] = await offline(1, 256, context => {
                const oscillator = context.createOscillator();
                oscillator.frequency.setValueAtTime(440, 0);
                oscillator.frequency.linearRampToValueAtTime(880, 128 / rate);
                oscillator.frequency.automationRate = rateMode;
                oscillator.start();
                return oscillator;
              });
              return output;
            };
            const aRate = await renderOscillator('a-rate');
            const kRate = await renderOscillator('k-rate');
            document.title = [
              Math.abs(aRate[0] - kRate[0]) < 1e-7,
              Math.abs(aRate[64] - kRate[64]) > 1e-3,
              kRate.every(Number.isFinite),
            ].join('|');
            """
        )
        #expect(title == "true|true|true")
    }

    @Test func constantOscillatorKeepsPhaseAcrossRenderQuanta() async throws {
        let title = try await render(
            """
            const start = 64;
            const frequency = 440;
            const [output] = await offline(1, 384, context => {
              const oscillator = context.createOscillator();
              oscillator.frequency.value = frequency;
              oscillator.start(start / rate);
              return oscillator;
            });
            const expected = frame => frame < start ? 0
              : Math.sin(2 * Math.PI * (frame - start) * frequency / rate);
            document.title = [0, 63, 64, 127, 128, 255, 256, 383].every(frame =>
              Math.abs(output[frame] - expected(frame)) < 1e-6);
            """
        )
        #expect(title == "true")
    }

    @Test func analyserReportsTheLatestSignal() async throws {
        let title = try await render(
            """
            let node;
            await offline(1, 4096, context => {
              const source = context.createOscillator();
              source.frequency.value = 64 * rate / 2048;
              source.start();
              return source.connect(node = context.createAnalyser());
            });
            const levels = new Float32Array(node.frequencyBinCount);
            const read = () => { node.getFloatFrequencyData(levels); return round(levels[64], 2); };
            const smoothed = [read(), read()];
            node.fftSize = 1024;
            node.fftSize = 2048;
            node.smoothingTimeConstant = 0;
            const samples = new Float32Array(2049).fill(7);
            node.getFloatTimeDomainData(samples);
            const bytes = new Uint8Array(1024), wave = new Uint8Array(2048);
            node.getByteFrequencyData(bytes);
            node.getByteTimeDomainData(wave);
            const context = new OfflineAudioContext(1, 128, rate);
            const fresh = new AnalyserNode(context, { fftSize: 64, minDecibels: -20, maxDecibels: -10 });
            fresh.getFloatFrequencyData(levels);
            const widest = (node, bin) => {
              // The distance between these limits is not a finite number.
              Object.assign(node, { minDecibels: -1.7e308, maxDecibels: 1.7e308 }).getByteFrequencyData(bytes);
              return bytes[bin];
            };
            document.title = [...smoothed, bytes[64], bytes[512], round(samples[8]), samples[2048], wave[8],
              wave[24], fresh.frequencyBinCount, levels[0], round(levels[64], 2),
              failure(() => { node.fftSize = 48; }), failure(() => { node.maxDecibels = -100; }),
              failure(() => { node.smoothingTimeConstant = 1.5; }),
              failure(() => node.getByteFrequencyData(levels)),
              failure(() => new AnalyserNode(context, { minDecibels: 0 })),
              widest(fresh, 8), widest(node, 64)].join('|');
            """
        )
        // The window averages 0.42 and a sine splits evenly between two bins. The
        // smoothing lets a fifth through. A period lasts 32 frames. The signal lies
        // halfway between the widest limits and silence below them.
        let level = 20 * log10(0.42 / 2 / 5)
        #expect(
            title == String(format: "%.2f|%.2f", level, level) + "|255|0|1.0000|7|255|0|32|-Infinity|"
                + String(format: "%.2f", level)
                + "|IndexSizeError|IndexSizeError|IndexSizeError|TypeError|IndexSizeError|0|127"
        )
    }

    @Test func waveShaperInterpolatesItsCurve() async throws {
        let title = try await render(
            """
            const shape = async (input, options) => {
              const [output] = await offline(1, 512, context =>
                constant(context, input).connect(new WaveShaperNode(context, options)));
              return round(output.at(-1));
            };
            const curve = [0, 0.5, 2];
            const levels = [await shape(0.5, { curve }), await shape(-3, { curve }), await shape(3, { curve }),
              await shape(0.25, {}), await shape(0.5, { curve, oversample: '4x' }),
              await shape(0.5, { curve, oversample: '2x' })];
            // Silence maps to the middle of the curve even without any source.
            const [silent] = await offline(1, 128, context => new WaveShaperNode(context, { curve }));
            // Squaring a tone near the Nyquist frequency folds its harmonic to 12 kHz
            // unless the node works at a higher rate.
            const alias = async oversample => {
              const [output] = await offline(1, 4800, context => {
                const source = context.createOscillator();
                source.frequency.value = 18000;
                source.start();
                const square = Float32Array.from({ length: 4097 }, (_, index) => (index / 2048 - 1) ** 2);
                return source.connect(new WaveShaperNode(context, { curve: square, oversample }));
              });
              let real = 0, imaginary = 0;
              for (let frame = 800; frame < 4800; frame++) {
                real += output[frame] * Math.cos(2 * Math.PI * 12000 * frame / rate) / 2000;
                imaginary += output[frame] * Math.sin(2 * Math.PI * 12000 * frame / rate) / 2000;
              }
              return Math.hypot(real, imaginary);
            };
            const node = new OfflineAudioContext(1, 128, rate).createWaveShaper();
            const array = Float32Array.of(0, 1);
            const initial = [node.curve, node.oversample];
            const short = failure(() => { node.curve = Float32Array.of(1); });
            node.curve = array;
            document.title = [...levels, silent[0], round(await alias('none'), 2), await alias('2x') < 0.01,
              ...initial, short, node.curve === array, failure(() => { node.curve = array; }),
              failure(() => { node.curve = [0, 1]; })].join('|');
            """
        )
        #expect(
            title == "1.2500|0.0000|2.0000|0.2500|1.2500|1.2500|0.5|0.50|true||none|"
                + "InvalidStateError|true|InvalidStateError|TypeError"
        )
    }

    @Test func delayInterpolatesAndEchoesInACycle() async throws {
        let title = try await render(
            """
            const [between] = await offline(1, 512, context =>
              impulse(context).connect(new DelayNode(context, { delayTime: 200.25 / rate })));
            const [echo] = await offline(1, 512, context => {
              const mix = context.createGain();
              const gain = new GainNode(context, { gain: 0.5 });
              // A cycle needs at least one block of 128 frames.
              const delay = context.createDelay();
              impulse(context).connect(mix).connect(delay).connect(gain).connect(mix);
              return mix;
            });
            const [muted] = await offline(1, 256, context => {
              const first = constant(context).connect(context.createGain());
              first.connect(context.createGain()).connect(first);
              return first;
            });
            const context = new OfflineAudioContext(1, 128, rate);
            const node = context.createDelay(2);
            document.title = [round(between[200]), round(between[201]), echo[0], echo[128], echo[256], echo[384],
              echo.filter(sample => sample !== 0).length, muted[0], node.delayTime.maxValue,
              failure(() => context.createDelay(0)), failure(() => context.createDelay(180)),
              failure(() => new DelayNode(context, { maxDelayTime: -1 }))].join('|');
            """
        )
        #expect(
            title == "0.7500|0.2500|1|0.5|0.25|0.125|4|0|2|"
                + "NotSupportedError|NotSupportedError|NotSupportedError"
        )
    }

    @Test func pannersPlaceSourcesWithEqualPower() async throws {
        let title = try await render(
            """
            const pan = async (channels, value) => {
              const output = await offline(2, 256, context =>
                constant(context, 1, channels).connect(new StereoPannerNode(context, { pan: value })));
              return output.map(channel => round(channel[0]));
            };
            const moved = await offline(2, 256, context => {
              const node = context.createStereoPanner();
              node.pan.setValueAtTime(5, 128 / rate);
              return constant(context).connect(node);
            });
            const place = async (options, listen = () => {}) => {
              const output = await offline(2, 128, context => {
                listen(context.listener);
                return constant(context).connect(new PannerNode(context, options));
              });
              return output.map(channel => round(channel[0]));
            };
            const cone = { positionZ: -1, coneInnerAngle: 60, coneOuterAngle: 120, coneOuterGain: 0.25 };
            const context = new OfflineAudioContext(1, 128, rate);
            const node = context.createPanner();
            const models = [{ panningModel: 'HRTF' }, { panningModel: 'equalpower' }]
              .map(options => new PannerNode(context, options).panningModel);
            const headRelated = context.createPanner();
            headRelated.panningModel = 'HRTF';
            headRelated.panningModel = 'other';
            document.title = [
              await pan(1, 0), await pan(1, 1), await pan(2, -1), moved.map(c => round(c[127])),
              moved.map(c => round(c[128])),
              await place({ positionX: 2 }), await place({ positionX: -2, distanceModel: 'exponential' }),
              await place({ positionX: 2 }, listener => listener.setOrientation(1, 0, 0, 0, 1, 0)),
              await offline(2, 128, context =>
                constant(context).connect(new PannerNode(context, { positionX: 2, panningModel: 'HRTF' }))
              ).then(([l, r]) => [l[0] === 0 && r[0] > 0 && l[127] > 0 && r[127] > l[127]].join()),
              await place({ positionX: 5 }, listener => { listener.positionX.value = 7; }),
              await place({ positionX: 4, distanceModel: 'linear', maxDistance: 7 }),
              await place({ ...cone, orientationX: 0, orientationZ: 1 }),
              await place({ ...cone, orientationX: 0, orientationZ: -1 }),
              await place({ ...cone, orientationX: 1, orientationZ: 1 }),
              [node.orientationX.value, node.panningModel, node.distanceModel, node.maxDistance],
              [...models, headRelated.panningModel,
               failure(() => new PannerNode(context, { panningModel: 'other' }))],
              [context.listener === context.listener, context.listener.forwardZ.value],
              [failure(() => { node.refDistance = -1; }), failure(() => { node.coneOuterGain = 2; }),
               failure(() => { node.maxDistance = 0; }), failure(() => { node.channelCount = 4; })],
            ].join('|');
            """
        )
        let expected = [
            "0.7071,0.7071", "0.0000,1.0000", "2.0000,0.0000", "0.7071,0.7071", "0.0000,1.0000",
            // Two units away, a source sounds half as loud under both models.
            "0.0000,0.5000", "0.5000,0.0000", "0.3536,0.3536",
            // Head-related panning delays the far ear and attenuates it without zeroing it out.
            "true", "0.5000,0.0000", "0.0000,0.5000",
            // Towards the listener, away from it, and halfway between both cones.
            "0.7071,0.7071", "0.1768,0.1768", "0.4419,0.4419",
            "1,equalpower,inverse,10000", "HRTF,equalpower,HRTF,TypeError", "true,-1",
            "RangeError,InvalidStateError,RangeError,NotSupportedError",
        ]
        #expect(title == expected.joined(separator: "|"))
    }

    @Test func hrtfPannersApplyInterauralDelayHeadShadowAndSymmetry() async throws {
        let title = try await render(
            """
            const analyze = async (options, startFrame = 0) => {
              const [left, right] = await offline(2, 512, context => {
                const source = context.createBufferSource();
                source.buffer = context.createBuffer(1, 1, rate);
                source.buffer.getChannelData(0)[0] = 1;
                source.start(startFrame / rate);
                return source.connect(new PannerNode(context, { panningModel: 'HRTF', ...options }));
              });
              const stats = samples => {
                let peakIndex = 0, peak = 0, energy = 0;
                for (let i = 0; i < samples.length; i++) {
                  const a = Math.abs(samples[i]);
                  energy += samples[i] * samples[i];
                  if (a > peak) { peak = a; peakIndex = i; }
                }
                return { peakIndex, peak, energy };
              };
              return {
                left: stats(left),
                right: stats(right),
                finite: left.every(Number.isFinite) && right.every(Number.isFinite),
              };
            };

            const onLeft = await analyze({ positionX: -2 });
            const onRight = await analyze({ positionX: 2 });
            const inFront = await analyze({ positionZ: -2 });
            const behind = await analyze({ positionZ: 2 });
            const above = await analyze({ positionY: 2, positionZ: -2 });
            // Impulse near a quantum boundary (frame 120) must ring the delayed far ear into quantum 1.
            const crossQuantum = await analyze({ positionX: -2 }, 120);
            // Moving source stays finite without NaN/Inf.
            const [movedL, movedR] = await offline(2, 512, context => {
              const panner = new PannerNode(context, { panningModel: 'HRTF', positionX: -2 });
              panner.positionX.linearRampToValueAtTime(2, 512 / rate);
              return constant(context).connect(panner);
            });

            const delta = onLeft.right.peakIndex - onLeft.left.peakIndex;
            document.title = [
              onLeft.finite && onRight.finite && inFront.finite && behind.finite && above.finite,
              onLeft.left.peakIndex < onLeft.right.peakIndex && delta >= 20 && delta <= 40,
              onLeft.left.energy > onLeft.right.energy && onLeft.right.energy > 0,
              onRight.right.peakIndex === onLeft.left.peakIndex && onRight.left.peakIndex === onLeft.right.peakIndex,
              Math.abs(onRight.right.energy - onLeft.left.energy) < 1e-6 &&
                Math.abs(onRight.left.energy - onLeft.right.energy) < 1e-6,
              inFront.left.peakIndex === inFront.right.peakIndex &&
                Math.abs(inFront.left.energy - inFront.right.energy) < 1e-6,
              Math.abs(inFront.left.energy - behind.left.energy) > 1e-4,
              Math.abs(inFront.left.energy - above.left.energy) > 1e-4,
              crossQuantum.right.peakIndex > 128 && crossQuantum.right.energy > 0,
              movedL.every(Number.isFinite) && movedR.every(Number.isFinite),
            ].join('|');
            """
        )
        #expect(title == "true|true|true|true|true|true|true|true|true|true")
    }

    @Test func splitterSeparatesChannels() async throws {
        let title = try await render(
            """
            const swapped = await offline(2, 128, context => {
              const source = context.createBufferSource();
              source.buffer = context.createBuffer(2, 128, rate);
              source.buffer.getChannelData(0).fill(1);
              source.buffer.getChannelData(1).fill(0.25);
              source.start();
              const splitter = source.connect(context.createChannelSplitter(3));
              const merger = context.createChannelMerger(2);
              splitter.connect(merger, 1, 0);
              splitter.connect(merger, 0, 1);
              splitter.connect(merger, 2, 0);
              splitter.connect(merger, 0, 0);
              splitter.disconnect(merger, 0, 0);
              return merger;
            });
            const context = new OfflineAudioContext(1, 128, rate);
            const node = new ChannelSplitterNode(context, { numberOfOutputs: 4 });
            document.title = [swapped[0][0], swapped[1][0], context.createChannelSplitter().numberOfOutputs,
              node.numberOfOutputs, node.channelCount, node.channelCountMode, node.channelInterpretation,
              failure(() => { node.channelCount = 2; }), failure(() => { node.channelCountMode = 'max'; }),
              failure(() => { node.channelInterpretation = 'speakers'; }),
              failure(() => context.createChannelSplitter(33)),
              failure(() => node.connect(context.destination, 4))].join('|');
            """
        )
        #expect(
            title == "0.25|1|6|4|4|explicit|discrete|InvalidStateError|InvalidStateError|"
                + "InvalidStateError|IndexSizeError|IndexSizeError"
        )
    }

    @Test func convolverAppliesItsImpulseResponse() async throws {
        let title = try await render(
            """
            const response = (context, channels) => {
              const buffer = context.createBuffer(channels, 400, rate);
              for (let channel = 0; channel < channels; channel++) {
                buffer.getChannelData(channel)[0] = 1;
                buffer.getChannelData(channel)[300] = 0.25 * (channel + 1);
              }
              return buffer;
            };
            const convolve = (channels, disableNormalization, source = impulse) =>
              offline(2, 1024, context => source(context).connect(
                new ConvolverNode(context, { buffer: response(context, channels), disableNormalization })));
            const [mono] = await convolve(1, true);
            const stereo = await convolve(2, true);
            const matrix = await convolve(4, true);
            const [step] = await convolve(1, true, context => constant(context, 1, 1, 500));
            const [normalized] = await convolve(1, false);
            const stray = Math.max(...mono.map((sample, frame) => frame % 300 ? Math.abs(sample) : 0));
            const context = new OfflineAudioContext(1, 128, rate);
            const node = context.createConvolver();
            document.title = [round(mono[0]), round(mono[300]), stray < 1e-6, stereo.map(c => round(c[300])),
              matrix.map(c => round(c[300])), [step[299], step[300], step[600], step[900]].map(v => round(v)),
              round(normalized[0] * 1000, 2), node.buffer, node.normalize,
              failure(() => { node.buffer = context.createBuffer(3, 8, rate); }),
              failure(() => { node.buffer = context.createBuffer(1, 8, 44100); }),
              failure(() => { node.buffer = {}; })].join('|');
            """
        )
        // The power of the response is the root of its mean square.
        let power = ((1 + 0.0625) / 400).squareRoot()
        let scale = String(format: "%.2f", 0.00125 / power * 44_100 / 48_000 * 1000)
        #expect(
            title == "1.0000|0.2500|true|0.2500,0.5000|1.0000,1.5000|1.0000,1.2500,0.2500,0.0000|\(scale)|"
                + "|true|NotSupportedError|NotSupportedError|TypeError"
        )
    }

    @Test func liveContextFeedsAnAnalyser() async throws {
        let page = Page(
            html: """
                <button>Start</button>
                <script>
                let node;
                document.querySelector('button').onclick = () => {
                  const context = new AudioContext();
                  const source = new ConstantSourceNode(context, { offset: 0.5 });
                  node = source.connect(new DelayNode(context, { delayTime: 0.005 }))
                    .connect(new AnalyserNode(context, { fftSize: 32 }));
                  source.start();
                };
                function read() {
                  const samples = new Float32Array(32);
                  node.getFloatTimeDomainData(samples);
                  return samples[31];
                }
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await click(page, session: session)
        let scripts = try #require(page.scripts)
        let deadline = ContinuousClock.now + .seconds(10)
        while try scripts.context.evaluate("read()").description != "0.5", .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try scripts.context.evaluate("read()").description == "0.5")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func offlineOscillatorThroughCompressorSatisfiesStandardInvariants() async throws {
        let title = try await render(
            """
            let comp;
            const [rendered] = await offline(1, 12000, context => {
              const osc = context.createOscillator();
              osc.type = 'triangle';
              osc.frequency.value = 440;
              comp = new DynamicsCompressorNode(context, {
                threshold: -24, knee: 30, ratio: 12, attack: 0.003, release: 0.25
              });
              osc.start(0);
              return osc.connect(comp);
            });
            // Instant attack/release/hard-knee edge case must remain finite (no NaN/Inf).
            const [instant] = await offline(1, 2048, context => {
              const osc = context.createOscillator();
              osc.type = 'sine';
              osc.frequency.value = 1000;
              const hard = new DynamicsCompressorNode(context, {
                threshold: -12, knee: 0, ratio: 4, attack: 0, release: 0
              });
              osc.start(0);
              return osc.connect(hard);
            });
            const preDelaySilent = rendered.slice(0, 288).every(sample => sample === 0);
            const hasSignal = rendered.slice(288).some(sample => Math.abs(sample) > 0.01);
            const allFinite = rendered.every(Number.isFinite) && instant.every(Number.isFinite);
            // Count positive zero-crossings in steady state [4000..8800] (0.1 s -> ~44 cycles at 440 Hz).
            let crossings = 0;
            let steadyPeak = 0;
            for (let i = 4000; i < 8800; i++) {
              steadyPeak = Math.max(steadyPeak, Math.abs(rendered[i]));
              if (rendered[i - 1] <= 0 && rendered[i] > 0) crossings++;
            }
            document.title = [
              preDelaySilent,
              hasSignal,
              allFinite,
              comp.reduction < -1,
              steadyPeak > 0.1 && steadyPeak < 1.0,
              crossings >= 43 && crossings <= 45,
            ].join('|');
            """
        )
        #expect(title == "true|true|true|true|true|true")
    }
}
