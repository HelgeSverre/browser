import DOM
import Foundation
import Networking
import Testing
import WebRTC

@testable import Web

@Suite("Web Audio")
struct ScriptWebAudioTests {
    @Test func destinationStreamLivesUntilItsTracksStop() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const context = new AudioContext();
                  const destination = context.createMediaStreamDestination();
                  const oscillator = context.createOscillator();
                  oscillator.frequency.value = 220;
                  const output = oscillator.connect(destination);
                  oscillator.start();
                  let repeated;
                  try { oscillator.start(); } catch (error) { repeated = error.name; }
                  const stream = destination.stream;
                  const track = stream.getAudioTracks()[0];
                  await context.close();
                  const afterClose = [output === destination, stream === destination.stream,
                                      track.readyState, context.state, oscillator.frequency.value, repeated];
                  track.stop();
                  document.title = [...afterClose, stream.active].join('|');
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true|true|live|closed|220|InvalidStateError|false")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func oscillatorProducesPCMForConnectedDestination() throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false)
        let destination = context.makeDestination()
        let oscillator = ScriptWebAudioOscillator(context: context)
        oscillator.connect(to: destination)

        let frames = FrameStore()
        let subscription = destination.addRawFrameHandler { frames.append($0) }
        try oscillator.start()
        context.render()
        destination.removeRawFrameHandler(subscription)

        let audio = frames.frames.compactMap { frame -> RTCPCMFrame? in
            guard case .audio(let pcm, _) = frame else { return nil }
            return pcm
        }
        #expect(!audio.isEmpty)
        #expect(audio.allSatisfy { $0.sampleRate == ScriptWebAudioContext.sampleRate })
        #expect(audio.allSatisfy { $0.channelCount == 1 })
        #expect(audio.contains { $0.samples.contains(where: { $0 != 0 }) })
        #expect(!destination.hasHandlers)
        context.close()
    }

    @Test func sourceReportsPCMFormatAndStopsHandlers() throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false)
        let destination = context.makeDestination()
        let settings = try #require(destination.audioSettings)
        #expect(settings.sampleRate == Double(ScriptWebAudioContext.sampleRate))
        #expect(settings.sampleSize == 16)
        #expect(settings.channelCount == 1)
        #expect(settings.latency == 0.01)

        _ = destination.addRawFrameHandler { _ in }
        #expect(destination.hasHandlers)
        destination.stop()
        #expect(!destination.hasHandlers)
        context.close()
    }

    @Test func closingContextSuppressesDestinationOutput() throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false)
        let destination = context.makeDestination()
        let oscillator = ScriptWebAudioOscillator(context: context)
        oscillator.connect(to: destination)
        let frames = FrameStore()
        let subscription = destination.addRawFrameHandler { frames.append($0) }
        try oscillator.start()
        context.render()
        let beforeClose = frames.frames.count

        context.close()
        context.render()

        #expect(context.currentState == "closed")
        #expect(frames.frames.count == beforeClose)
        #expect(!destination.hasHandlers)
        destination.removeRawFrameHandler(subscription)
    }

    @Test func liveDestinationUsesTheDocumentOutputAfterActivation() throws {
        let documentAudio = DocumentAudio()
        let output = TestWebAudioOutput()
        documentAudio.makeWebAudioOutput = { _ in output }
        let context = ScriptWebAudioContext(automaticallyRenders: false, sampleRate: 8_000)
        let destination = ScriptAudioNode(
            .destination,
            in: context,
            inputs: 1,
            channels: .init(count: 2, mode: .explicit)
        )
        context.setDefaultDestination(destination, documentAudio: documentAudio)
        let source = ScriptAudioNode(
            .constant(.init()),
            in: context,
            inputs: 0,
            params: [.init(default: 0.25)]
        )
        source.connect(to: destination)
        context.withGraph { $0.start(source.id, at: 0) }

        // Connecting to a default destination is not enough to make a page
        // audible. The same source begins to render once activation starts it.
        context.render()
        #expect(output.frames.isEmpty)
        #expect(!output.playing)

        context.start()
        context.render()
        let frame = try #require(output.frames.first)
        #expect(frame.sampleRate == 48_000)
        #expect(frame.channelCount == 2)
        #expect(frame.samples.count == ScriptWebAudioContext.framesPerRender * 2)
        #expect(frame.samples.allSatisfy { abs($0 - 0.25) < 0.001 })
        #expect(output.playing)

        context.setSuspended(true)
        #expect(!output.playing)
        context.setSuspended(false)
        context.render()
        #expect(output.playing)

        documentAudio.setTabMuted(true)
        #expect(output.muted)
        documentAudio.setTabMuted(false)
        #expect(!output.muted)

        context.close()
        #expect(output.stopped)
        #expect(!output.playing)
    }

    @Test func liveDestinationFlushesAFiniteLowRateSourceBeforeStopping() throws {
        let documentAudio = DocumentAudio()
        let output = TestWebAudioOutput()
        documentAudio.makeWebAudioOutput = { _ in output }
        let context = ScriptWebAudioContext(automaticallyRenders: false, sampleRate: 8_000)
        let destination = ScriptAudioNode(
            .destination,
            in: context,
            inputs: 1,
            channels: .init(count: 2, mode: .explicit)
        )
        context.setDefaultDestination(destination, documentAudio: documentAudio)
        let source = ScriptAudioNode(
            .constant(.init()),
            in: context,
            inputs: 0,
            params: [.init(default: 0.25)]
        )
        source.connect(to: destination)
        context.withGraph {
            $0.start(source.id, at: 0)
            $0.stop(source.id, at: 100 / 8_000)
        }

        context.start()
        context.render()
        context.render()

        #expect(output.frames.count == 2)
        let first = try #require(output.frames.first)
        let second = try #require(output.frames.last)
        #expect(first.samples.allSatisfy { abs($0 - 0.25) < 0.001 })
        #expect(second.samples.prefix(230).allSatisfy { abs($0 - 0.25) < 0.001 })
        let fade: [Float] = [5 / 24, 5 / 24, 1 / 6, 1 / 6, 1 / 8, 1 / 8, 1 / 12, 1 / 12, 1 / 24, 1 / 24]
        #expect(zip(second.samples[230..<240], fade).allSatisfy { abs($0 - $1) < 0.000_001 })
        #expect(second.samples.dropFirst(240).allSatisfy { $0 == 0 })
        #expect(!output.playing)
        #expect(!context.isBusy)
        #expect(!context.isRendering)
    }

    @Test func liveDestinationFlushesAnAudibleSingleFrameTail() throws {
        let documentAudio = DocumentAudio()
        let output = TestWebAudioOutput()
        documentAudio.makeWebAudioOutput = { _ in output }
        let context = ScriptWebAudioContext(automaticallyRenders: false, sampleRate: 12_700)
        let destination = ScriptAudioNode(
            .destination,
            in: context,
            inputs: 1,
            channels: .init(count: 2, mode: .explicit)
        )
        context.setDefaultDestination(destination, documentAudio: documentAudio)
        let source = ScriptAudioNode(
            .constant(.init()),
            in: context,
            inputs: 0,
            params: [.init(default: 0.25)]
        )
        source.connect(to: destination)
        context.withGraph {
            $0.start(source.id, at: 0)
            $0.stop(source.id, at: 128 / 12_700)
        }

        context.start()
        context.render()
        context.render()

        #expect(output.frames.count == 2)
        let tail = try #require(output.frames.last)
        #expect(tail.samples[0] == 0.25)
        #expect(tail.samples[1] == 0.25)
        #expect(!output.playing)
        #expect(!context.isBusy)
    }

    @Test func liveDestinationStopsAfterFiniteTailWhileAStreamStaysOpen() throws {
        let documentAudio = DocumentAudio()
        let output = TestWebAudioOutput()
        documentAudio.makeWebAudioOutput = { _ in output }
        let context = ScriptWebAudioContext(automaticallyRenders: false, sampleRate: 8_000)
        let speaker = ScriptAudioNode(
            .destination,
            in: context,
            inputs: 1,
            channels: .init(count: 2, mode: .explicit)
        )
        context.setDefaultDestination(speaker, documentAudio: documentAudio)
        let stream = context.makeDestination()
        let frames = FrameStore()
        let subscription = stream.addRawFrameHandler { frames.append($0) }
        let source = ScriptAudioNode(
            .constant(.init()),
            in: context,
            inputs: 0,
            params: [.init(default: 0.25)]
        )
        source.connect(to: speaker)
        source.connect(to: stream)
        context.withGraph {
            $0.start(source.id, at: 0)
            $0.stop(source.id, at: 100 / 8_000)
        }

        context.start()
        for _ in 0..<3 { context.render() }

        #expect(output.frames.count == 2)
        #expect(!output.playing)
        #expect(frames.frames.count == 3)
        #expect(context.isBusy)
        stream.removeRawFrameHandler(subscription)
        #expect(!context.isBusy)
        context.close()
    }

    @Test func workletProcessesSignalAndSilenceInItsOwnRealm() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const ctx = new OfflineAudioContext(1, 256, 48000);
                  const url = URL.createObjectURL(new Blob([`
                    class Scale extends AudioWorkletProcessor {
                      constructor(options) {
                        super();
                        this.factor = options.processorOptions.scale;
                        this.port.onmessage = event => this.factor = event.data;
                      }
                      process(inputs, outputs) {
                        const signal = inputs[0][0];
                        let peak = 0;
                        for (let i = 0; i < signal.length; ++i) {
                          peak = Math.max(peak, Math.abs(signal[i]));
                          outputs[0][0][i] = signal[i] * this.factor;
                        }
                        this.port.postMessage([currentFrame, peak, typeof document]);
                        return true;
                      }
                    }
                    registerProcessor("scale", Scale);
                  `], {type:"text/javascript"}));
                  await ctx.audioWorklet.addModule(url);
                  await ctx.audioWorklet.addModule(url);
                  URL.revokeObjectURL(url);
                  const options = {processorOptions: {scale: 2}};
                  const node = new AudioWorkletNode(ctx, "scale", options);
                  options.processorOptions.scale = 5;
                  const source = ctx.createBufferSource();
                  source.buffer = ctx.createBuffer(1, 256, 48000);
                  source.buffer.getChannelData(0).fill(-0.25, 0, 128);
                  const levels = [];
                  node.port.onmessage = e => levels.push(e.data.join(':'));
                  source.connect(node).connect(ctx.destination);
                  source.start();
                  const result = (await ctx.startRendering()).getChannelData(0);
                  window.result = [node instanceof AudioNode, node.port instanceof MessagePort,
                    result[0], result[128]];
                  window.levels = levels;
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.document.documentTitle == nil)
        #expect(
            try page.scripts?.context.evaluate("[result,levels].join('|')").description
                == "true,true,-0.5,0|0:0.25:undefined,128:0:undefined"
        )
    }

    @Test func liveWorkletReceivesMessagesAndStopsAfterAProcessorError() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const ctx = new AudioContext({sinkId: {type: 'none'}});
                  const url = URL.createObjectURL(new Blob([`
                    class Probe extends AudioWorkletProcessor {
                      constructor() {
                        super();
                        this.port.onmessage = e => this.factor = e.data;
                      }
                      process(inputs) {
                        if (this.sent) throw Error('finished');
                        if (inputs[0].length && this.factor) {
                          this.port.postMessage(inputs[0][0][0] * this.factor);
                          this.sent = true;
                        }
                        return true;
                      }
                    }
                    registerProcessor('probe', Probe);
                  `], {type: 'text/javascript'}));
                  await ctx.audioWorklet.addModule(url);
                  URL.revokeObjectURL(url);
                  const node = new AudioWorkletNode(ctx, 'probe', {numberOfOutputs: 0});
                  const level = new Promise(resolve => node.port.onmessage = e => resolve(e.data));
                  const error = new Promise(resolve => node.onprocessorerror = e => resolve(e.type));
                  node.port.postMessage(3);
                  const source = ctx.createConstantSource();
                  source.offset.value = 0.25;
                  source.connect(node);
                  source.start();
                  const result = [await level, await error];
                  await ctx.close();
                  document.title = [...result, ctx.state].join('|');
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await finishTasks(of: page, session: session) { page.document.documentTitle != nil }
        #expect(page.title == "0.75|processorerror|closed")
        #expect(page.scripts?.webAudio.hasPending == false)
    }

    @Test func workletBootstrapsBeforeConnection() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const ctx = new AudioContext({sinkId: {type: "none"}});
                  const url = URL.createObjectURL(new Blob([`
                    class Inverter extends AudioWorkletProcessor {
                      constructor() {
                        super();
                        console.log("starting processor");
                        this.port.onmessage = ({data}) => {
                          try {
                            const module = new WebAssembly.Module(data);
                            this.invert = new WebAssembly.Instance(module).exports.f;
                            this.port.postMessage("ready");
                          } catch (e) {
                            console.error(e.name);
                            this.port.postMessage(e.name);
                          }
                        };
                        this.port.postMessage("request");
                      }
                      process(inputs, outputs) {
                        if (this.invert && inputs[0].length) {
                          outputs[0][0][0] = this.invert(inputs[0][0][0]);
                          this.port.postMessage(outputs[0][0][0]);
                          this.invert = null;
                        }
                        return true;
                      }
                    }
                    registerProcessor("invert", Inverter);
                  `], {type: "text/javascript"}));
                  await ctx.audioWorklet.addModule(url);
                  URL.revokeObjectURL(url);
                  const node = new AudioWorkletNode(ctx, "invert");
                  // (func (export "f") (param f32) (result f32) local.get 0 f32.neg)
                  const binary = new Uint8Array([0,97,115,109,1,0,0,0,1,6,1,96,1,125,1,125,
                    3,2,1,0,7,5,1,1,102,0,0,10,7,1,5,0,32,0,140,11]);
                  const trace = [];
                  node.port.onmessage = async ({data}) => {
                    trace.push(data);
                    if (data === "request") {
                      node.port.postMessage(new ArrayBuffer(0));
                    } else if (data === "CompileError") {
                      node.port.postMessage(binary.buffer, [binary.buffer]);
                      trace.push(binary.byteLength);
                    } else if (data === "ready") {
                      const source = ctx.createConstantSource();
                      source.offset.value = 0.25;
                      source.connect(node).connect(ctx.destination);
                      source.start();
                    } else {
                      await ctx.close();
                      document.title = [...trace, ctx.state].join("|");
                    }
                  };
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await finishTasks(of: page, session: session) { page.document.documentTitle != nil }
        #expect(page.title == "request|CompileError|0|ready|-0.25|closed")
        #expect(page.console.snapshot.contains { $0.level == .log && $0.text.contains("starting processor") })
        #expect(page.console.snapshot.contains { $0.level == .error && $0.text.contains("CompileError") })
        #expect(page.scripts?.webAudio.hasPending == false)
    }

    @Test(arguments: [false, true])
    func workletRespectsCompilationPolicy(allow: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy"
                      content="script-src 'unsafe-inline' blob: \(allow ? "'wasm-unsafe-eval'" : "")">
                <script>
                (async () => {
                  const ctx = new OfflineAudioContext(1, 128, 48000);
                  const url = URL.createObjectURL(new Blob([`
                    registerProcessor("check", class extends AudioWorkletProcessor {
                      process() {
                        try {
                          new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0]));
                          this.port.postMessage("compiled");
                        } catch (e) { this.port.postMessage(e.name); }
                        return false;
                      }
                    });
                  `], {type: "text/javascript"}));
                  await ctx.audioWorklet.addModule(url);
                  URL.revokeObjectURL(url);
                  const node = new AudioWorkletNode(ctx, "check");
                  node.port.onmessage = e => document.title = e.data;
                  node.connect(ctx.destination);
                  await ctx.startRendering();
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await finishTasks(of: page, session: session)
        #expect(page.title == (allow ? "compiled" : "CompileError"))
    }

    @Test func closingWorkletInterruptsPendingProcessorWork() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const ctx = new AudioContext({sinkId: {type:"none"}});
                  const url = URL.createObjectURL(new Blob([`
                    registerProcessor("busy", class extends AudioWorkletProcessor {
                      constructor() {
                        super();
                        this.port.onmessage = () => {
                          this.port.postMessage("started");
                          const end = Date.now() + 3000;
                          while (Date.now() < end) {}
                          console.error("ran past close");
                        };
                      }
                      process() { return true; }
                    });
                  `], {type: "text/javascript"}));
                  await ctx.audioWorklet.addModule(url);
                  URL.revokeObjectURL(url);
                  const node = new AudioWorkletNode(ctx, "busy");
                  node.port.onmessage = async e => {
                    await ctx.close();
                    document.title = e.data + "-" + ctx.state;
                  };
                  node.port.postMessage(1);
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await finishTasks(of: page, session: session) { page.document.documentTitle != nil }
        #expect(page.title == "started-closed")
        #expect(!page.console.snapshot.contains { $0.text.contains("ran past close") })
    }

    @Test func workletRegistrationAndModuleFailures() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const ctx = new AudioContext({sinkId:{type:"none"}});
                  const errors = [];
                  for (const code of [
                    'registerProcessor("", class {})',
                    'registerProcessor("bad", () => {})',
                    'registerProcessor("a", class {}); registerProcessor("a", class {})',
                    'export const ='
                  ]) {
                    const url = URL.createObjectURL(new Blob([code], {type:'text/javascript'}));
                    try { await ctx.audioWorklet.addModule(url); } catch (e) { errors.push(e.name); }
                    URL.revokeObjectURL(url);
                  }
                  try { new AudioWorkletNode(ctx, 'missing'); } catch (e) { errors.push(e.name); }
                  await ctx.close();
                  document.title = errors.join('|');
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "NotSupportedError|TypeError|NotSupportedError|SyntaxError|InvalidStateError")
    }

    @Test func offlineRenderAppliesGainToEveryFrame() async throws {
        let title = try await run(
            """
            const context = new OfflineAudioContext(1, 128, 48000);
            const source = new ConstantSourceNode(context, { offset: 0.5 });
            const gain = context.createGain();
            gain.gain.value = 0.5;
            const events = [];
            source.onended = () => events.push('ended');
            context.oncomplete = event => {
              events.push(event instanceof OfflineAudioCompletionEvent, event.renderedBuffer === result);
              document.title = [data.length, data.every(v => v === 0.25), result.numberOfChannels,
                                context.state, context.currentTime === 128 / 48000, ...events].join('|');
            };
            const returned = source.connect(gain).connect(context.destination);
            source.start();
            source.stop(128 / 48000);
            const rendering = context.startRendering();
            const repeated = await context.startRendering().catch(error => error.name);
            const result = await rendering;
            const data = result.getChannelData(0);
            events.push(returned === context.destination, repeated);
            """
        )
        #expect(title == "128|true|1|closed|true|ended|true|InvalidStateError|true|true")
    }

    @Test func offlineAudioContextSuspendAndResumeMutatesGraphMidRender() async throws {
        let title = try await run(
            """
            const rate = 48000;
            const context = new OfflineAudioContext(1, 512, rate);
            const source = new ConstantSourceNode(context, { offset: 1 });
            const gain = context.createGain();
            gain.gain.value = 1;
            source.connect(gain).connect(context.destination);
            source.start();

            // Invalid/out-of-range/duplicate suspend calls reject properly.
            const resumeBeforeStart = await context.resume().catch(e => e.name);
            const neg = await context.suspend(-0.1).catch(e => e.name);
            const tooLate = await context.suspend(512 / rate).catch(e => e.name);
            const nanErr = await context.suspend(NaN).catch(e => e.name);
            const infErr = await context.suspend(Infinity).catch(e => e.name);

            const s0 = context.suspend(0);
            const s1 = context.suspend(128 / rate);
            // 129/rate floors to the same quantum (128) as 128/rate.
            const dupQuantum = await context.suspend(129 / rate).catch(e => e.name);

            const log = [];
            s0.then(() => {
              log.push('s0:' + context.state + ':' + (context.currentTime === 0));
              gain.gain.value = 0.5;
              return context.resume();
            });
            s1.then(async () => {
              log.push('s1:' + context.state + ':' + (context.currentTime === 128 / rate));
              const past = await context.suspend(128 / rate).catch(e => e.name);
              log.push('past:' + past);
              // Schedule a second suspend at quantum 256 while paused at 128.
              context.suspend(256 / rate).then(() => {
                log.push('s2:' + (context.currentTime === 256 / rate));
                gain.gain.value = 0.125;
                return context.resume();
              });
              gain.gain.value = 0.25;
              await context.resume();
            });

            const buffer = await context.startRendering();
            const data = buffer.getChannelData(0);
            const q0 = data.slice(0, 128).every(v => v === 0.5);
            const q1 = data.slice(128, 256).every(v => v === 0.25);
            const q2 = data.slice(256, 512).every(v => v === 0.125);
            const afterClosedSuspend = await context.suspend(128 / rate).catch(e => e.name);
            const afterClosedResume = await context.resume().catch(e => e.name);

            document.title = [
              resumeBeforeStart, neg, tooLate, nanErr, infErr, dupQuantum,
              log.join(','), q0, q1, q2, context.state, afterClosedSuspend, afterClosedResume,
            ].join('|');
            """
        )
        #expect(
            title
                == [
                    "InvalidStateError", "InvalidStateError", "InvalidStateError",
                    "TypeError", "TypeError", "InvalidStateError",
                    "s0:suspended:true,s1:suspended:true,past:InvalidStateError,s2:true",
                    "true", "true", "true", "closed", "InvalidStateError", "InvalidStateError",
                ].joined(separator: "|")
        )
    }

    @Test func mergerPlacesEachInputInItsOwnChannel() async throws {
        let title = try await run(
            """
            const context = new OfflineAudioContext(2, 256, 48000);
            const merger = context.createChannelMerger(2);
            [0.25, -0.75].forEach((offset, input) => {
              const source = new ConstantSourceNode(context, { offset });
              source.connect(merger, 0, input);
              source.start();
            });
            merger.connect(context.destination);
            const buffer = await context.startRendering();
            const mono = new OfflineAudioContext(1, 128, 48000);
            const player = new AudioBufferSourceNode(mono, { buffer });
            player.connect(mono.destination);
            player.start();
            const mixed = await mono.startRendering();
            document.title = [buffer.getChannelData(0).every(v => v === 0.25),
                              buffer.getChannelData(1).every(v => v === -0.75),
                              mixed.getChannelData(0).every(v => v === -0.25)].join('|');
            """
        )
        #expect(title == "true|true|true")
    }

    /// Expected values come from the formulas in the standard, computed in script.
    @Test func automationFollowsItsFormulas() async throws {
        let title = try await run(
            """
            const rate = 32768, length = 512, at = frame => frame / rate;
            async function render(schedule, setup = () => {}) {
              const context = new OfflineAudioContext(1, length, rate);
              const source = context.createConstantSource();
              setup(source.offset);
              const returned = schedule(source.offset);
              source.connect(context.destination);
              source.start();
              const data = (await context.startRendering()).getChannelData(0);
              return returned === source.offset ? data : [];
            }
            const matches = (data, expected) => data.length === length
              && data.every((value, frame) => Math.abs(value - expected(frame)) < 1e-6);
            const linear = f => f < 100 ? 0 : f < 356 ? (f - 100) / 256 : 1;
            const results = [
              matches(await render(p => p.setValueAtTime(0, at(100)).linearRampToValueAtTime(1, at(356)),
                                   p => p.value = 0), linear),
              matches(await render(p => p.setValueCurveAtTime([1, 3], 0, at(96))
                                         .linearRampToValueAtTime(-1, at(383)).setValueAtTime(2, at(383))),
                      f => f < 96 ? 1 + 2 * f / 96 : f < 383 ? 3 - 4 * (f - 96) / 287 : 2),
              matches(await render(p => p.setTargetAtTime(7, at(32), at(16))
                                         .linearRampToValueAtTime(2, at(320.5))),
                      f => f < 32 ? 1 : f < 320.5 ? 1 + (f - 32) / 288.5 : 2),
              matches(await render(p => p.setValueAtTime(1, 0).exponentialRampToValueAtTime(4, at(256))),
                      f => f < 256 ? 4 ** (f / 256) : 4),
              matches(await render(p => p.setTargetAtTime(0, at(64), at(32))),
                      f => f < 64 ? 1 : Math.exp(-(f - 64) / 32)),
              matches(await render(p => p.setValueCurveAtTime([0, 1, 0.5], at(128), at(256))),
                      f => f < 128 ? 1 : f < 256 ? (f - 128) / 128 : f < 384 ? 1 - (f - 256) / 256 : 0.5),
              matches(await render(p => p.setValueAtTime(0, 0).linearRampToValueAtTime(1, at(256))
                                         .cancelAndHoldAtTime(at(128))),
                      f => Math.min(f, 128) / 256),
              matches(await render(p => p.setValueCurveAtTime([3, 5], at(128), at(256))
                                         .cancelAndHoldAtTime(at(128))), () => 1),
              matches(await render(p => p.setValueAtTime(0, 0).linearRampToValueAtTime(1, at(256))
                                         .cancelAndHoldAtTime(at(128)).linearRampToValueAtTime(0, at(384))),
                      f => f < 128 ? f / 256 : f < 384 ? 0.5 * (384 - f) / 256 : 0),
              matches(await render(p => p.setValueAtTime(3, at(128)).setValueAtTime(5, at(256))
                                         .cancelScheduledValues(at(256))),
                      f => f < 128 ? 1 : 3),
              matches(await render(p => p.setValueAtTime(3, at(64)), p => p.automationRate = 'k-rate'),
                      f => f < 128 ? 1 : 3),
            ];
            const p = new AudioContext().createGain().gain;
            const failures = [() => p.setValueAtTime(1, -1), () => p.exponentialRampToValueAtTime(0, 1),
              () => p.setValueCurveAtTime([1], 0, 1), () => p.setValueCurveAtTime([1, 2], 0, 1)
                                                            .setValueAtTime(1, 0.5), () => p.value = NaN]
              .map(f => { try { f(); return 'none'; } catch (error) { return error.name; } });
            document.title = [...results, ...failures].join('|');
            """
        )
        #expect(
            title == "true|true|true|true|true|true|true|true|true|true|true|"
                + "RangeError|RangeError|InvalidStateError|NotSupportedError|TypeError"
        )
    }

    @Test func sourcesPlayBetweenTheirStartAndStopTimes() async throws {
        let title = try await run(
            """
            const rate = 48000;
            const context = new OfflineAudioContext(1, 512, rate);
            const source = context.createConstantSource();
            source.connect(context.destination);
            source.start(100 / rate);
            source.stop(300 / rate);
            const constant = (await context.startRendering()).getChannelData(0);

            const second = new OfflineAudioContext(1, 256, rate);
            const tone = new OscillatorNode(second, { frequency: rate / 64 });
            tone.connect(second.destination);
            tone.start(64 / rate);
            const sine = (await second.startRendering()).getChannelData(0);
            const third = new OfflineAudioContext(1, 128, rate);
            const high = new OscillatorNode(third, { frequency: rate / 4, detune: 1200 });
            high.connect(third.destination);
            high.start(0.5 / rate);
            const silent = (await third.startRendering()).getChannelData(0);
            const errors = [() => source.start(), () => second.createOscillator().stop(),
                            () => second.createOscillator().start(-1), () => { tone.type = 'custom'; }]
              .map(f => { try { f(); return 'none'; } catch (error) { return error.name; } });
            document.title = [
              constant.every((v, f) => v === (f >= 100 && f < 300 ? 1 : 0)),
              sine.every((v, f) => Math.abs(v - (f < 64 ? 0 : Math.sin(2 * Math.PI * f / 64))) < 1e-6),
              silent.every(v => v === 0),
              ...errors].join('|');
            """
        )
        #expect(title == "true|true|true|InvalidStateError|InvalidStateError|RangeError|InvalidStateError")
    }

    @Test func connectionsSumAndDisconnect() async throws {
        let title = try await run(
            """
            const context = new OfflineAudioContext(1, 128, 48000);
            const [a, b, c, modulator] = [0.5, 0.25, 0.125, 1].map(offset => {
              const source = new ConstantSourceNode(context, { offset });
              source.start();
              return source;
            });
            const gain = context.createGain();
            gain.connect(context.destination);
            for (const source of [a, b, c, a]) source.connect(gain);
            modulator.connect(gain.gain);
            c.disconnect(gain);
            const errors = [() => c.disconnect(gain), () => c.disconnect(gain.gain),
                            () => a.connect(gain, 1), () => a.connect(gain, 0, 1), () => a.connect({}),
                            () => a.connect(new OfflineAudioContext(1, 1, 48000).destination)]
              .map(f => { try { f(); return 'none'; } catch (error) { return error.name; } });
            const data = (await context.startRendering()).getChannelData(0);
            document.title = [data.every(v => v === 1.5), ...errors].join('|');
            """
        )
        #expect(
            title == "true|InvalidAccessError|InvalidAccessError|IndexSizeError|IndexSizeError|TypeError|"
                + "InvalidAccessError"
        )
    }

    @Test func buffersShareStorageUntilPlaybackAcquiresThem() async throws {
        let title = try await run(
            """
            const context = new OfflineAudioContext(1, 16, 8000);
            const buffer = context.createBuffer(1, 4, 8000);
            const channel = buffer.getChannelData(0);
            channel.set([1, 2, 3, 4]);
            const copied = new Float32Array(3);
            buffer.copyFromChannel(copied, 0, 2);
            buffer.copyToChannel(new Float32Array([5, 6, 7]), 0, 3);
            const stable = channel === buffer.getChannelData(0);
            const source = context.createBufferSource();
            source.buffer = buffer;
            source.playbackRate.value = 0.5;
            source.loop = true;
            source.loopStart = 1 / 8000;
            source.loopEnd = 3 / 8000;
            source.connect(context.destination);
            source.start();
            const detached = channel.length;
            buffer.getChannelData(0)[0] = 9;
            const errors = [() => { source.buffer = buffer; }, () => buffer.getChannelData(1),
                            () => context.createBuffer(0, 1, 8000), () => context.createBuffer(1, 0, 8000),
                            () => new AudioBuffer({ length: 1 })]
              .map(f => { try { f(); return 'none'; } catch (error) { return error.name; } });
            const data = Array.from((await context.startRendering()).getChannelData(0)).slice(0, 10);
            document.title = [copied, stable, detached, Array.from(buffer.getChannelData(0)), data, ...errors]
              .join('|');
            """
        )
        #expect(
            title == "3,4,0|true|0|9,2,3,5|1,1.5,2,2.5,3,2.5,2,2.5,3,2.5|"
                + "InvalidStateError|IndexSizeError|NotSupportedError|NotSupportedError|TypeError"
        )
    }

    @Test func bufferPlaybackFollowsItsRateLoopAndDuration() async throws {
        let title = try await run(
            """
            const rate = 8192, at = frame => frame / rate;
            async function play(options, offset, duration) {
              const context = new OfflineAudioContext(1, 8, rate);
              const buffer = context.createBuffer(1, 8, rate);
              buffer.getChannelData(0).set([1, 2, 3, 4, 5, 6, 7, 8]);
              const source = new AudioBufferSourceNode(context, { buffer, ...options });
              source.connect(context.destination);
              source.start(0, at(offset), at(duration));
              return (await context.startRendering()).getChannelData(0).join();
            }
            const loop = { loop: true, loopStart: at(2), loopEnd: at(4) };
            document.title = [
              await play({ ...loop, playbackRate: -1 }, 6, 99),
              await play(loop, 0, 99),
              await play(loop, 6, 99),
              await play({ playbackRate: 0.5 }, 6, 99),
              await play({ detune: 1200 }, 1, 6),
            ].join('|');
            """
        )
        // Half speed reads past the last frame along the slope into it.
        #expect(
            title == "7,6,5,4,3,4,3,4|1,2,3,4,3,4,3,4|3,4,3,4,3,4,3,4|7,7.5,8,8.5,0,0,0,0|2,4,6,0,0,0,0,0"
        )
    }

    @Test(arguments: ["http://audio.example.test/", "https://audio.example.test/"])
    func interfacesExistInEveryWindow(url: String) async throws {
        let title = try await run(
            """
            const names = ['BaseAudioContext', 'AudioContext', 'OfflineAudioContext', 'AudioNode', 'AudioParam',
              'AudioBuffer', 'AudioScheduledSourceNode', 'AudioDestinationNode', 'ConstantSourceNode',
              'OscillatorNode', 'GainNode', 'AudioBufferSourceNode', 'ChannelMergerNode',
              'MediaStreamAudioDestinationNode', 'OfflineAudioCompletionEvent', 'MediaStream',
              'DynamicsCompressorNode', 'BiquadFilterNode', 'IIRFilterNode', 'AnalyserNode', 'WaveShaperNode',
              'DelayNode', 'StereoPannerNode', 'ChannelSplitterNode', 'ConvolverNode', 'PannerNode',
              'AudioListener'];
            const context = new AudioContext();
            const gain = context.createGain();
            gain.connect(context.destination);
            const getter = (type, name) => Object.getOwnPropertyDescriptor(type.prototype, name).get;
            const failures = [
              () => getter(GainNode, 'gain').call(context.createOscillator()),
              () => getter(AudioParam, 'value').call(gain),
              () => getter(BaseAudioContext, 'destination').call({}),
              () => AudioNode.prototype.connect.call(context, gain),
              () => AudioScheduledSourceNode.prototype.start.call(gain),
              () => AudioBuffer.prototype.getChannelData.call(gain, 0),
              () => new AudioNode(), () => GainNode(context), () => new GainNode({})]
              .map(f => { try { f(); return 'none'; } catch (error) { return error.name; } });
            const rejection = await OfflineAudioContext.prototype.startRendering.call(context)
              .catch(error => error.name);
            document.title = [names.filter(name => typeof window[name] !== 'function').length,
              gain instanceof AudioNode && gain instanceof EventTarget, gain.context === context,
              context.createMediaStreamDestination().stream.getAudioTracks().length,
              ...new Set(failures), rejection].join('|');
            """,
            url: url
        )
        #expect(title == "0|true|true|1|TypeError|TypeError")
    }

    /// The page's first click runs `unlock`, as pages that wait for a gesture do.
    @Test(arguments: [false, true])
    func clickUnlocksAContext(createdBeforeClick: Bool) async throws {
        let page = livePage(
            """
            \(createdBeforeClick ? "context = new AudioContext();" : "")
            unlock = async () => {
              context ??= new AudioContext();
              const initial = context.state;
              context.onstatechange = () => log.push(context.state);
              if (context.state === 'suspended') await context.resume();
              const stream = context.createMediaStreamDestination();
              const source = context.createConstantSource();
              source.connect(stream);
              const start = context.currentTime;
              source.start();
              source.stop(start + 0.02);
              await new Promise(resolve => { source.onended = resolve; });
              document.title = [initial, ...log, context.currentTime >= start + 0.02].join('|');
            };
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await click(page, session: session)
        try await finishTasks(of: page, session: session) { page.title.contains("|") }
        #expect(page.title == "suspended|running|true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func resumeWaitsForTheFirstActivation() async throws {
        let page = livePage(
            """
            context = new AudioContext();
            const source = context.createOscillator();
            source.connect(context.destination);
            source.start();
            context.onstatechange = () => log.push('event');
            context.resume().then(() => log.push(context.state));
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Task.sleep(for: .milliseconds(30))
        try await finishTasks(of: page, session: session)
        let scripts = try #require(page.scripts)
        let state = "[context.state, context.currentTime > 0, ...log].join()"
        #expect(try scripts.context.evaluate(state).description == "suspended,false")
        #expect(try !liveGraph(of: page).isRendering)

        try await click(page, session: session)
        try await finishTasks(of: page, session: session) {
            try scripts.context.evaluate("log.length > 1 && context.currentTime > 0").description == "true"
        }
        #expect(try scripts.context.evaluate(state).description == "running,true,running,event")
        #expect(page.diagnostics.isEmpty)
    }

    /// The frame's inline script runs before the frame joins its parent page.
    @Test(
        arguments: [
            (true, "autoplay"), (false, "autoplay"), (true, "autoplay 'none'"), (false, "autoplay 'none'"),
        ]
    )
    func frameStartsWithItsParentsActivation(clickedBefore: Bool, allow: String) async throws {
        let page = livePage(
            """
            onmessage = event => { document.title = [document.title, event.data].join('|'); };
            const insert = () => {
              const frame = document.createElement('iframe');
              frame.allow = "\(allow)";
              frame.sandbox = 'allow-scripts';
              frame.srcdoc = `<script>
                const context = new AudioContext();
                parent.postMessage(context.state, '*');
                context.resume().then(() => parent.postMessage(context.state, '*'));
              <\\/script>`;
              document.body.append(frame);
            };
            \(clickedBefore ? "unlock = insert" : "insert()");
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        if clickedBefore { try await click(page, session: session) }
        try await finishTasks(of: page, session: session) { page.title.contains("suspended") }
        if !clickedBefore {
            try await finishTasks(of: page, session: session)
            #expect(page.title == "|suspended")
            try await click(page, session: session)
        }
        let isDelegated = allow == "autoplay"
        if isDelegated {
            try await finishTasks(of: page, session: session) { page.title.contains("running") }
        }
        try await finishTasks(of: page, session: session)
        #expect(page.title == (isDelegated ? "|suspended|running" : "|suspended"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func closingSettlesAPendingResumeAndReleasesTheContext() async throws {
        let page = livePage(
            """
            const begin = () => {
              const context = new AudioContext();
              context.resume().catch(error => log.push(error.name));
              context.close().then(() => log.push(context.state));
              return context;
            };
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        weak var graph = try liveGraph(of: page, from: "begin()")
        try await finishTasks(of: page, session: session)
        let scripts = try #require(page.scripts)
        #expect(try scripts.context.evaluate("log.join()").description == "InvalidStateError,closed")
        scripts.context.collectCycles()
        #expect(graph == nil)
    }

    @Test func startedSourceKeepsADroppedContextUntilItEnds() async throws {
        let page = livePage(
            """
            const begin = () => {
              const context = new AudioContext();
              const source = context.createConstantSource();
              source.onended = () => log.push('ended');
              source.start();
              source.stop(0.01);
              return context;
            };
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await click(page, session: session)
        try await finishTasks(of: page, session: session)
        weak var graph = try liveGraph(of: page, from: "begin()")
        let scripts = try #require(page.scripts)
        scripts.context.collectCycles()
        #expect(graph != nil)
        try await finishTasks(of: page, session: session) {
            try graph == nil || scripts.context.evaluate("log.length").description == "1"
        }
        try await finishTasks(of: page, session: session)
        #expect(try scripts.context.evaluate("log.join()").description == "ended")
        scripts.context.collectCycles()
        #expect(graph == nil)
    }

    @Test func activeCaptureAllowsAContextToStart() async throws {
        let page = livePage("context = new AudioContext(); context.resume().then(() => log.push('resumed'));")
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)
        #expect(try scripts.context.evaluate("context.state").description == "suspended")

        let microphone = ScriptWebAudioContext(automaticallyRenders: false).makeDestination()
        let track = ScriptMediaTrack(kind: .audio, source: microphone, events: scripts.events)
        track.registerInput(in: scripts)
        try await finishTasks(of: page, session: session)
        #expect(
            try scripts.context.evaluate("[context.state, ...log].join()").description == "running,resumed"
        )
        track.stop()
    }

    @Test func suspendedTimeStandsStillUntilResume() async throws {
        let page = livePage(
            """
            unlock = async () => {
              const wait = () => new Promise(resolve => setTimeout(resolve, 30));
              context = new AudioContext();
              await context.resume();
              await wait();
              await context.suspend();
              const stopped = context.currentTime;
              context.createOscillator().start();
              await wait();
              const held = [context.state, stopped > 0, context.currentTime === stopped];
              await context.resume();
              await wait();
              const resumed = [context.state, context.currentTime > stopped];
              await context.close();
              const names = await Promise.all(['close', 'resume', 'suspend']
                .map(name => context[name]().catch(error => error.name)));
              document.title = [...held, ...resumed, context.state, ...names,
                                context.createGain() instanceof GainNode].join('|');
            };
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await click(page, session: session)
        try await finishTasks(of: page, session: session) { page.title.contains("|") }
        #expect(
            page.title == "suspended|true|true|running|true|closed|"
                + "InvalidStateError|InvalidStateError|InvalidStateError|true"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func timerRunsOnlyWhileASourcePlaysInAnOpenPage() async throws {
        let page = livePage("unlock = () => { context = new AudioContext(); };")
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await click(page, session: session)
        try await finishTasks(of: page, session: session)
        let graph = try liveGraph(of: page)
        #expect(graph.currentState == "running")
        #expect(!graph.isRendering)
        let start = graph.currentTime
        try await Task.sleep(for: .milliseconds(20))
        #expect(graph.currentTime > start)

        let scripts = try #require(page.scripts)
        _ = try scripts.context.evaluate("const source = context.createOscillator(); source.start();")
        #expect(graph.isRendering)
        page.close()
        #expect(graph.currentState == "closed")
        #expect(!graph.isRendering)
        let end = graph.currentTime
        try await Task.sleep(for: .milliseconds(20))
        #expect(graph.currentTime == end)
    }

    @Test(arguments: [48_000.0, 44_100])
    func liveGraphMixesForStreamConsumers(sampleRate: Double) throws {
        let context = ScriptWebAudioContext(automaticallyRenders: false, sampleRate: sampleRate)
        let destination = context.makeDestination()
        let gain = ScriptAudioNode(.gain, in: context, inputs: 1, params: [.init(default: 0.5)])
        let source = ScriptAudioNode(
            .constant(.init()),
            in: context,
            inputs: 0,
            params: [.init(default: 0.5)]
        )
        source.connect(to: gain)
        gain.connect(to: destination)
        context.withGraph { $0.start(source.id, at: 0) }
        #expect(context.currentState == "suspended")

        let frames = FrameStore()
        let subscription = destination.addRawFrameHandler { frames.append($0) }
        #expect(context.currentState == "running")
        context.render(ticks: 2)
        context.render(ticks: 3)
        let samples = frames.frames.enumerated().map { index, frame -> [Int16] in
            guard case .audio(let pcm, let timestamp) = frame else { return [] }
            #expect(timestamp == UInt32(index * 480))
            return pcm.samples
        }
        #expect(samples == Array(repeating: Array(repeating: 8192, count: 480), count: 5))
        // Five frames last 50 ms, and the graph renders ahead by less than one frame.
        #expect((0.05..<0.06).contains(context.currentTime))

        destination.removeRawFrameHandler(subscription)
        #expect(context.currentState == "suspended")
        context.close()
    }

    @Test func closingThePageStopsAnOfflineRender() async throws {
        let page = Page(
            html: """
                <title>ready</title>
                <script>
                function begin() {
                  const context = new OfflineAudioContext(1, 1 << 26, 48000);
                  const source = context.createOscillator();
                  source.connect(context.destination);
                  source.start();
                  context.oncomplete = () => { document.title = 'complete'; };
                  context.startRendering().then(() => { document.title = 'resolved'; });
                }
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        let tasks = try #require(page.scripts?.webAudio)
        _ = try page.scripts?.context.evaluate("begin()")
        #expect(tasks.hasPending)
        page.close()
        #expect(!tasks.hasPending)
        #expect(tasks.nextDeadline == nil)
        #expect(page.title == "ready")
    }

    @Test func renderingKeepsDroppedNodesUntilTheyFinish() async throws {
        let page = Page(
            html: """
                <script>
                const log = [];
                function begin() {
                  const context = new OfflineAudioContext(1, 256, 48000);
                  const player = context.createBufferSource();
                  player.buffer = context.createBuffer(1, 64, 48000);
                  player.onended = event => log.push(event.type, event.target === player);
                  player.connect(context.createGain()).connect(context.destination);
                  player.start();
                  context.oncomplete = event => log.push(event.type, event.target === context);
                  context.startRendering();
                  return context;
                }
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)
        weak var graph: ScriptAudioGraph?
        do {
            guard case .object(let object) = try scripts.context.evaluate("begin()") else {
                Issue.record("Expected a context")
                return
            }
            graph = (object.hostState as? ScriptAudioContextState)?.graph
        }
        #expect(graph != nil)
        scripts.context.collectCycles()
        try await finishTasks(of: page, session: session)
        #expect(try scripts.context.evaluate("log.join()").description == "ended,true,complete,true")
        #expect(page.diagnostics.isEmpty)
        scripts.context.collectCycles()
        #expect(graph == nil)
    }

    @Test func closedOfflineGraphLeavesItsRenderingThread() async throws {
        weak var released: ScriptOfflineAudioGraph?
        let completions = FrameStore()
        do {
            let graph = ScriptOfflineAudioGraph(channelCount: 1, length: 1 << 26, sampleRate: 48_000)
            let destination = ScriptAudioNode(.destination, in: graph, inputs: 1)
            graph.render(destination.id) { _ in completions.append(.audio(Self.silence, timestamp: 0)) }
            graph.close()
            released = graph
        }
        // The rendering closure holds the last reference until it returns.
        let deadline = ContinuousClock.now + .seconds(20)
        while released != nil, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(released == nil)
        #expect(completions.frames.isEmpty)
    }

    private static let silence = try! RTCPCMFrame(samples: [0], sampleRate: 48_000, channelCount: 1)

    /// Runs an async script body and returns the title it leaves behind.
    /// A canonical RIFF/WAVE file with 16-bit PCM samples.
    private static func wave(channels: [[Int16]], sampleRate: Int) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let count = channels.count
        let frames = channels.first?.count ?? 0
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + frames * count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(count))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * count * 2))
        append(UInt16(count * 2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(frames * count * 2))
        for frame in 0..<frames { for channel in channels { append(channel[frame]) } }
        return data
    }

    @Test func decodeAudioDataDecodesTransfersAndReportsFailures() async throws {
        let left = (0..<100).map { Int16(($0 - 50) * 300) }
        let right = left.map { -$0 }
        let stereo = Self.wave(channels: [left, right], sampleRate: 8000).base64EncodedString()
        let title = try await run(
            """
            const bytes = Uint8Array.from(atob("\(stereo)"), c => c.charCodeAt(0));
            const bytesAgain = bytes.slice();
            const context = new OfflineAudioContext(1, 128, 8000);
            const log = [];
            let synchronous = true;
            const input = bytes.buffer;
            let viaCallback;
            const pending = context.decodeAudioData(input, buffer => {
              viaCallback = buffer;
              log.push("success:" + !synchronous);
            });
            synchronous = false;
            const decoded = await pending;
            const left = decoded.getChannelData(0), right = decoded.getChannelData(1);
            const exact = left.every((v, i) => Math.abs(v - (i - 50) * 300 / 32768) < 1e-6) &&
              right.every((v, i) => Math.abs(v + (i - 50) * 300 / 32768) < 1e-6);
            log.push(decoded instanceof AudioBuffer, decoded === viaCallback, decoded.length,
                     decoded.numberOfChannels, decoded.sampleRate, exact, input.byteLength, input.detached);
            log.push(await context.decodeAudioData(input).catch(e => e.name + ":" + (e instanceof DOMException)));

            // The result takes the sample rate of the context.
            const fast = await new OfflineAudioContext(1, 128, 16000).decodeAudioData(bytesAgain.buffer);
            log.push(fast.sampleRate, Math.abs(fast.length - 200) <= 4);

            let failure;
            log.push(await context.decodeAudioData(new Uint8Array([1, 2, 3, 4]).buffer, undefined,
              error => { failure = error; }).catch(e => e.name));
            log.push(failure && failure.name, await context.decodeAudioData(new ArrayBuffer(0)).catch(e => e.name));
            log.push(await context.decodeAudioData({ detached: true }).catch(e => e.name));
            log.push(await context.decodeAudioData(5).catch(e => e.name));
            log.push(await context.decodeAudioData(new ArrayBuffer(8), 5).catch(e => e.name));
            document.title = log.join("|");
            """
        )
        #expect(
            title
                == [
                    "success:true", "true", "true", "100", "2", "8000", "true", "0", "true",
                    "DataCloneError:true", "16000", "true", "EncodingError", "EncodingError",
                    "EncodingError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
    }

    func run(
        _ script: String,
        url: String = "https://audio.example.test/"
    ) async throws -> String {
        let page = Page(
            html: """
                <script>
                (async () => {
                  \(script)
                })().catch(error => { document.title = String(error); });
                </script>
                """,
            url: URL(string: url)!
        )
        page.audio.makeWebAudioOutput = { _ in TestWebAudioOutput() }
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await finishTasks(of: page, session: session)
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    func livePage(_ script: String) -> Page {
        let page = Page(
            html: """
                <button>Start</button>
                <script>
                let context, unlock;
                const log = [];
                \(script)
                document.querySelector('button').onclick = () => unlock?.();
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        page.audio.makeWebAudioOutput = { _ in TestWebAudioOutput() }
        return page
    }

    private func liveGraph(of page: Page, from script: String = "context") throws -> ScriptWebAudioContext {
        let value = try #require(page.scripts).context.evaluate(script)
        guard case .object(let object) = value else { throw CancellationError() }
        return try #require((object.hostState as? ScriptAudioContextState)?.graph as? ScriptWebAudioContext)
    }

    func click(_ page: Page, session: BrowserSession) async throws {
        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(
                    phase,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
    }

    /// Runs tasks until none remain, or until a condition holds when one is given.
    private func finishTasks(
        of page: Page,
        session: BrowserSession,
        until isDone: (() throws -> Bool)? = nil
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        func isPending() throws -> Bool {
            if let isDone { return try !isDone() }
            return page.nextTaskDeadline != nil || page.scripts?.webAudio.hasPending == true
        }
        while try isPending(), .now < deadline {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    @Test func mediaElementAudioSourceNodeValidation() async throws {
        let title = try await run(
            """
            const context = new AudioContext();
            const otherContext = new AudioContext();
            const offline = new OfflineAudioContext(1, 128, 48000);
            const audio = document.createElement('audio');
            const video = document.createElement('video');
            const div = document.createElement('div');

            const fromFactory = context.createMediaElementSource(audio);
            const fromCtor = new MediaElementAudioSourceNode(context, { mediaElement: video });
            const fromOther = otherContext.createMediaElementSource(audio);
            fromFactory.connect(context.destination);

            const errors = [
              () => context.createMediaElementSource(audio),
              () => new MediaElementAudioSourceNode(context, { mediaElement: video }),
              () => context.createMediaElementSource(div),
              () => new MediaElementAudioSourceNode(context, { mediaElement: div }),
              () => new MediaElementAudioSourceNode(context, {}),
              () => new MediaElementAudioSourceNode(context),
              () => new MediaElementAudioSourceNode(offline, { mediaElement: document.createElement('audio') }),
              () => AudioContext.prototype.createMediaElementSource.call(offline, document.createElement('audio')),
              () => context.createMediaElementSource(),
            ].map(fn => { try { fn(); return 'none'; } catch (error) { return error.name; } });

            document.title = [
              MediaElementAudioSourceNode.length,
              fromFactory instanceof MediaElementAudioSourceNode,
              fromFactory instanceof AudioNode,
              fromFactory instanceof AudioScheduledSourceNode,
              fromFactory.mediaElement === audio,
              fromCtor.mediaElement === video,
              fromOther.mediaElement === audio,
              fromFactory.numberOfInputs,
              fromFactory.numberOfOutputs,
              fromFactory.context === context,
              typeof offline.createMediaElementSource,
              ...errors,
            ].join('|');
            """
        )
        #expect(
            title
                == [
                    "2", "true", "true", "false", "true", "true", "true", "0", "1", "true", "undefined",
                    "InvalidStateError", "InvalidStateError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
    }

    @Test func connectedMediaSourceSurvivesDroppingItsWrapperUntilClose() async throws {
        let page = livePage("context = new AudioContext({sinkId: {type: 'none'}});")
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)
        let source = TestAudioFrameSource()
        scripts.context.globalObject["stream"] = .object(
            try ScriptMedia.makeLocalStream(kind: .audio, source: source, in: scripts)
        )
        try scripts.context.evaluate(
            """
            context.createMediaStreamSource(stream).connect(context.destination);
            let unused = context.createMediaStreamSource(stream);
            unused.connect(context.destination);
            unused.disconnect(); unused = null;
            """
        )
        scripts.context.collectCycles()
        #expect(source.handlerCount == 1)
        try scripts.context.evaluate("context.close()")
        try await finishTasks(of: page, session: session)
        scripts.context.collectCycles()
        #expect(source.handlerCount == 0)
    }

    @Test func mediaStreamAudioSourceNodeValidationSelectionAndPCMPull() async throws {
        let page = livePage(
            """
            context = new AudioContext({ sampleRate: 48000 });
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)

        let source1 = TestAudioFrameSource()
        let source2 = TestAudioFrameSource()
        let videoSource = TestAudioFrameSource()
        let stream1Obj = try ScriptMedia.makeLocalStream(kind: .audio, source: source1, in: scripts)
        let stream2Obj = try ScriptMedia.makeLocalStream(kind: .audio, source: source2, in: scripts)
        let videoStreamObj = try ScriptMedia.makeLocalStream(kind: .video, source: videoSource, in: scripts)
        let track1Obj = try #require((stream1Obj.hostState as? ScriptMediaStream)?.tracks.first)
        let track2Obj = try #require((stream2Obj.hostState as? ScriptMediaStream)?.tracks.first)
        let track1 = try #require(track1Obj.hostState as? ScriptMediaTrack)
        let track2 = try #require(track2Obj.hostState as? ScriptMediaTrack)

        let track1IsSmaller = Array(track1.id.utf16).lexicographicallyPrecedes(track2.id.utf16)
        let (smallerSource, largerSource) = track1IsSmaller ? (source1, source2) : (source2, source1)

        scripts.context.globalObject["track1"] = .object(track1Obj)
        scripts.context.globalObject["track2"] = .object(track2Obj)
        scripts.context.globalObject["videoOnlyStream"] = .object(videoStreamObj)

        let check = try scripts.context.evaluate(
            """
            (() => {
              const offline = new OfflineAudioContext(1, 128, 48000);
              const emptyStream = new MediaStream();
              const combined = new MediaStream([track2, track1]);
              const fromFactory = context.createMediaStreamSource(combined);
              const fromCtor = new MediaStreamAudioSourceNode(context, { mediaStream: combined });
              globalThis.destNode = context.createMediaStreamDestination();
              fromFactory.connect(destNode);
              globalThis.streamSourceNode = fromFactory;
              globalThis.streamSourceCtorNode = fromCtor;
              globalThis.combinedStream = combined;

              const errors = [
                () => context.createMediaStreamSource(emptyStream),
                () => new MediaStreamAudioSourceNode(context, { mediaStream: emptyStream }),
                () => context.createMediaStreamSource(videoOnlyStream),
                () => new MediaStreamAudioSourceNode(offline, { mediaStream: combined }),
                () => AudioContext.prototype.createMediaStreamSource.call(offline, combined),
                () => new MediaStreamAudioSourceNode(context, {}),
                () => new MediaStreamAudioSourceNode(context),
                () => context.createMediaStreamSource({}),
                () => context.createMediaStreamSource(),
              ].map(fn => { try { fn(); return 'none'; } catch (error) { return error.name; } });

              return [
                MediaStreamAudioSourceNode.length,
                fromFactory instanceof MediaStreamAudioSourceNode,
                fromFactory instanceof AudioNode,
                fromFactory instanceof AudioScheduledSourceNode,
                fromFactory.mediaStream === combined,
                fromCtor.mediaStream === combined,
                fromFactory.numberOfInputs,
                fromFactory.numberOfOutputs,
                fromFactory.context === context,
                typeof offline.createMediaStreamSource,
                ...errors,
              ].join('|');
            })()
            """
        ).description
        #expect(
            check
                == [
                    "2", "true", "true", "false", "true", "true", "0", "1", "true", "undefined",
                    "InvalidStateError", "InvalidStateError", "InvalidStateError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
        #expect(smallerSource.handlerCount == 2)
        #expect(largerSource.handlerCount == 0)

        guard case .object(let destObj) = try scripts.context.evaluate("destNode") else {
            Issue.record("Expected destNode object")
            return
        }
        let destNode = try #require(
            (destObj.hostState as? ScriptAudioNodeState)?.node as? ScriptWebAudioDestinationSource
        )
        let live = try liveGraph(of: page)
        let outputFrames = FrameStore()
        let subscription = destNode.addRawFrameHandler { outputFrames.append($0) }
        defer { destNode.removeRawFrameHandler(subscription) }

        let positiveFrame = try RTCPCMFrame(
            samples: [Int16](repeating: 16_384, count: ScriptWebAudioContext.framesPerRender),
            sampleRate: ScriptWebAudioContext.sampleRate,
            channelCount: 1
        )
        let negativeFrame = try RTCPCMFrame(
            samples: [Int16](repeating: -16_384, count: ScriptWebAudioContext.framesPerRender),
            sampleRate: ScriptWebAudioContext.sampleRate,
            channelCount: 1
        )
        smallerSource.deliver(.audio(positiveFrame, timestamp: 0))
        largerSource.deliver(.audio(negativeFrame, timestamp: 0))

        live.render()
        // The live context can render a silent quantum as soon as the stream
        // consumer is attached. Ignore only those leading silent frames. A
        // non-silent frame still has to come from the selected source.
        let nonSilent = outputFrames.frames.compactMap { frame -> RTCPCMFrame? in
            guard case .audio(let pcm, _) = frame,
                pcm.samples.contains(where: { $0 != 0 })
            else { return nil }
            return pcm
        }
        let pcm = try #require(nonSilent.first)
        #expect(pcm.frameCount == ScriptWebAudioContext.framesPerRender)
        #expect(pcm.samples.allSatisfy { $0 > 10_000 })
        #expect(nonSilent.allSatisfy { $0.samples.allSatisfy { $0 > 10_000 } })

        // Releasing node references detaches raw frame handlers cleanly.
        if case .object(let nodeObj) = try scripts.context.evaluate("streamSourceNode"),
            let state = nodeObj.hostState as? ScriptAudioNodeState
        {
            state.releaseReferences()
        }
        if case .object(let nodeObj) = try scripts.context.evaluate("streamSourceCtorNode"),
            let state = nodeObj.hostState as? ScriptAudioNodeState
        {
            state.releaseReferences()
        }
        #expect(smallerSource.handlerCount == 0)
        #expect(largerSource.handlerCount == 0)
    }

    @Test func periodicWaveValidatesInputsAndSynthesizesNormalizedAndUnnormalizedWaveforms() async throws {
        let title = try await run(
            """
            function errName(fn) {
              try { fn(); return "none"; } catch (e) { return e.name; }
            }

            // 1. Validation & constructor/factory edge cases.
            const sampleRate = 48000;
            const probe = new OfflineAudioContext(1, 128, sampleRate);
            const validation = [
              typeof PeriodicWave === "function",
              PeriodicWave.length === 1,
              BaseAudioContext.prototype.createPeriodicWave.length === 2,
              OscillatorNode.prototype.setPeriodicWave.length === 1,
              new PeriodicWave(probe) instanceof PeriodicWave,
              probe.createPeriodicWave([0, 1], [0, 0]) instanceof PeriodicWave,
              errName(() => PeriodicWave(probe)) === "TypeError",
              errName(() => new PeriodicWave({})) === "TypeError",
              errName(() => new PeriodicWave(probe, { real: [0] })) === "IndexSizeError",
              errName(() => new PeriodicWave(probe, { imag: [0] })) === "IndexSizeError",
              errName(() => new PeriodicWave(probe, { real: [0, 1], imag: [0, 1, 2] })) === "IndexSizeError",
              errName(() => probe.createPeriodicWave([0], [0])) === "IndexSizeError",
              errName(() => probe.createPeriodicWave([0, 1], [0, 1, 2])) === "IndexSizeError",
              errName(() => probe.createPeriodicWave([0, NaN], [0, 0])) === "TypeError",
              errName(() => new OscillatorNode(probe, { type: "custom" })) === "InvalidStateError",
              errName(() => new OscillatorNode(probe, { periodicWave: null })) === "TypeError",
              errName(() => new OscillatorNode(probe, { periodicWave: {} })) === "TypeError",
              errName(() => probe.createOscillator().setPeriodicWave({})) === "TypeError",
            ];

            // 2. Cosine wave with DC offset ignored + normalization vs disableNormalization.
            async function renderWave(wave, frequency, useConstructorOption) {
              const ctx = new OfflineAudioContext(1, 128, sampleRate);
              const osc = useConstructorOption
                ? new OscillatorNode(ctx, { type: "square", frequency, periodicWave: wave })
                : (() => {
                    const o = ctx.createOscillator();
                    o.frequency.value = frequency;
                    o.setPeriodicWave(wave);
                    return o;
                  })();
              const typeBefore = osc.type;
              const setCustomErr = errName(() => { osc.type = "custom"; });
              osc.connect(ctx.destination);
              osc.start(0);
              const buf = await ctx.startRendering();
              return { samples: buf.getChannelData(0), typeBefore, setCustomErr };
            }

            // f = 1500 Hz at 48000 Hz => exact 32 samples per cycle.
            const f = 1500;
            // Normalized: real = [5, 2], imag = [9, 0] -> DC ignored, normalized peak = 1 => cos(2*pi*k/32).
            const normWave = probe.createPeriodicWave(new Float32Array([5, 2]), new Float32Array([9, 0]));
            const norm = await renderWave(normWave, f, false);

            // Unnormalized: disableNormalization: true => 2 * cos(2*pi*k/32).
            const unnormWave = new PeriodicWave(probe, { real: [5, 2], disableNormalization: true });
            const unnorm = await renderWave(unnormWave, f, true);

            // Default PeriodicWave (no real/imag) => sin(2*pi*k/32).
            const defaultWave = new PeriodicWave(probe);
            const defSin = await renderWave(defaultWave, f, false);

            // Band-limiting: only 2nd harmonic at f = 15000 Hz => 30000 Hz > Nyquist (24000 Hz) => silent.
            const highHarmonicWave = probe.createPeriodicWave([0, 0, 1], [0, 0, 0]);
            const bandLimited = await renderWave(highHarmonicWave, 15000, false);

            // Switching from custom back to built-in updates type.
            const oscSwitch = new OscillatorNode(probe, { periodicWave: normWave });
            const switchChecks = [oscSwitch.type === "custom"];
            oscSwitch.type = "triangle";
            switchChecks.push(oscSwitch.type === "triangle");

            function maxDiff(samples, expectedFn) {
              let worst = 0;
              for (let k = 0; k < samples.length; k++) {
                const d = Math.abs(samples[k] - expectedFn(k));
                if (d > worst) worst = d;
              }
              return worst;
            }

            const normErr = maxDiff(norm.samples, k => Math.cos(2 * Math.PI * k / 32));
            const unnormErr = maxDiff(unnorm.samples, k => 2 * Math.cos(2 * Math.PI * k / 32));
            const defSinErr = maxDiff(defSin.samples, k => Math.sin(2 * Math.PI * k / 32));
            const bandLimitedMax = maxDiff(bandLimited.samples, () => 0);

            document.title = [
              validation.every(Boolean),
              norm.typeBefore === "custom",
              norm.setCustomErr === "InvalidStateError",
              unnorm.typeBefore === "custom",
              normErr < 1e-3,
              unnormErr < 2e-3,
              defSinErr < 1e-3,
              bandLimitedMax === 0,
              switchChecks.every(Boolean),
            ].every(Boolean) ? "ok" : JSON.stringify({
              validation,
              normType: norm.typeBefore,
              setCustomErr: norm.setCustomErr,
              unnormType: unnorm.typeBefore,
              normErr,
              unnormErr,
              defSinErr,
              bandLimitedMax,
              switchChecks,
            });
            """
        )
        #expect(title == "ok")
    }

    @Test func latencyHintBaseLatencyOutputLatencyAndValidation() async throws {
        let title = try await run(
            """
            function errName(fn) {
              try { fn(); return "none"; } catch (e) { return e.name; }
            }

            const defCtx = new AudioContext();
            const interactive = new AudioContext({ latencyHint: "interactive" });
            const balanced = new AudioContext({ latencyHint: "balanced" });
            const playback = new AudioContext({ latencyHint: "playback" });
            const zero = new AudioContext({ latencyHint: 0 });
            const negZero = new AudioContext({ latencyHint: -0 });
            const custom = new AudioContext({ latencyHint: 0.02, sampleRate: 48000 });
            const huge = new AudioContext({ latencyHint: 100 });
            const fromToString = new AudioContext({ latencyHint: { toString() { return "balanced"; } } });
            const customRate = new AudioContext({ latencyHint: "interactive", sampleRate: 24000 });
            const offline = new OfflineAudioContext(1, 128, 48000);

            const getter = name => Object.getOwnPropertyDescriptor(AudioContext.prototype, name).get;
            const errors = [
              errName(() => new AudioContext({ latencyHint: -0.01 })),
              errName(() => new AudioContext({ latencyHint: -1 })),
              errName(() => new AudioContext({ latencyHint: NaN })),
              errName(() => new AudioContext({ latencyHint: Infinity })),
              errName(() => new AudioContext({ latencyHint: -Infinity })),
              errName(() => new AudioContext({ latencyHint: "fast" })),
              errName(() => new AudioContext({ latencyHint: "" })),
              errName(() => new AudioContext({ latencyHint: "0.05" })),
              errName(() => new AudioContext({ latencyHint: null })),
              errName(() => new AudioContext({ latencyHint: {} })),
              errName(() => getter("baseLatency").call(offline)),
              errName(() => getter("outputLatency").call(offline)),
              errName(() => AudioContext.prototype.getOutputTimestamp.call(offline)),
              errName(() => AudioContext.prototype.getOutputTimestamp.call({})),
            ];

            // Unstarted context returns zeroed output timestamp.
            const initialTs = defCtx.getOutputTimestamp();
            const secondTs = defCtx.getOutputTimestamp();

            const checks = [
              typeof defCtx.baseLatency === "number" && Number.isFinite(defCtx.baseLatency),
              typeof defCtx.outputLatency === "number" && defCtx.outputLatency >= 0,
              defCtx.baseLatency === interactive.baseLatency,
              zero.baseLatency > 0 && zero.baseLatency === negZero.baseLatency,
              zero.baseLatency <= interactive.baseLatency,
              interactive.baseLatency < balanced.baseLatency,
              balanced.baseLatency < playback.baseLatency,
              playback.baseLatency < huge.baseLatency,
              Math.abs(custom.baseLatency - 1024 / 48000) < 1e-12,
              fromToString.baseLatency === balanced.baseLatency,
              Math.abs(customRate.baseLatency - interactive.baseLatency * 2) < 1e-12,
              typeof offline.baseLatency === "undefined",
              typeof offline.outputLatency === "undefined",
              typeof offline.getOutputTimestamp === "undefined",
              AudioContext.prototype.getOutputTimestamp.length === 0,
              initialTs !== secondTs,
              initialTs.contextTime === 0 && initialTs.performanceTime === 0,
              Object.keys(initialTs).sort().join(",") === "contextTime,performanceTime",
            ];

            await Promise.all([
              defCtx, interactive, balanced, playback, zero, negZero, custom, huge, fromToString, customRate,
            ].map(c => c.close()));

            document.title = [checks.every(Boolean), ...errors].join("|");
            """
        )
        #expect(
            title
                == [
                    "true",
                    "RangeError", "RangeError",
                    "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
    }

    @Test func outputTimestampTracksRunningSuspendsAndResetsOnClose() async throws {
        let page = livePage(
            """
            context = new AudioContext();
            const beforeRun = context.getOutputTimestamp();
            unlock = async () => {
              const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
              await context.resume();
              await wait(25);
              const t1 = context.getOutputTimestamp();
              const perf1 = performance.now();
              const cur1 = context.currentTime;
              await wait(25);
              const t2 = context.getOutputTimestamp();
              await context.suspend();
              const paused1 = context.getOutputTimestamp();
              await wait(25);
              const paused2 = context.getOutputTimestamp();
              await context.resume();
              await wait(25);
              const resumed = context.getOutputTimestamp();
              await context.close();
              const afterClose = context.getOutputTimestamp();

              document.title = [
                beforeRun.contextTime === 0 && beforeRun.performanceTime === 0,
                t1.contextTime > 0 && t1.contextTime <= cur1 + 1e-9,
                t1.performanceTime >= 0 && t1.performanceTime <= perf1 + 1,
                t2.contextTime > t1.contextTime,
                t2.performanceTime >= t1.performanceTime,
                paused1.contextTime >= t2.contextTime,
                paused2.contextTime === paused1.contextTime && paused2.performanceTime === paused1.performanceTime,
                resumed.contextTime > paused2.contextTime,
                afterClose.contextTime === 0 && afterClose.performanceTime === 0,
              ].join("|");
            };
            """
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await click(page, session: session)
        try await finishTasks(of: page, session: session) { page.title.contains("|") }
        #expect(page.title == "true|true|true|true|true|true|true|true|true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func audioContextSinkIdAndAudioSinkInfoOptionsAndValidation() async throws {
        let title = try await run(
            """
            function errName(fn) {
              try { fn(); return "none"; } catch (e) { return e.name; }
            }

            const defaultCtx = new AudioContext();
            const explicitEmpty = new AudioContext({ sinkId: "" });
            const silentCtx = new AudioContext({ sinkId: { type: "none" } });
            const offline = new OfflineAudioContext(1, 128, 48000);

            // Silent sink allows starting without user activation.
            await silentCtx.resume();
            const sinkInfo1 = silentCtx.sinkId;
            const sinkInfo2 = silentCtx.sinkId;

            const getter = name => Object.getOwnPropertyDescriptor(AudioContext.prototype, name).get;
            const sinkTypeGetter = Object.getOwnPropertyDescriptor(AudioSinkInfo.prototype, "type").get;

            const syncErrors = [
              errName(() => new AudioSinkInfo()),
              errName(() => sinkTypeGetter.call({})),
              errName(() => new AudioContext({ sinkId: null })),
              errName(() => new AudioContext({ sinkId: {} })),
              errName(() => new AudioContext({ sinkId: { type: "speaker" } })),
              errName(() => new AudioContext({ sinkId: "missing-device" })),
              errName(() => getter("sinkId").call(offline)),
              errName(() => getter("onsinkchange").call(offline)),
            ];

            const asyncErrors = [
              await defaultCtx.setSinkId().catch(e => e.name),
              await defaultCtx.setSinkId(null).catch(e => e.name),
              await defaultCtx.setSinkId(undefined).catch(e => e.name),
              await defaultCtx.setSinkId({}).catch(e => e.name),
              await defaultCtx.setSinkId({ type: "bad" }).catch(e => e.name),
              await defaultCtx.setSinkId("missing-device").catch(e => e.name),
              await AudioContext.prototype.setSinkId.call(offline, "").catch(e => e.name),
            ];

            await defaultCtx.close();
            const closedErr = await defaultCtx.setSinkId({ type: "none" }).catch(e => e.name);
            await explicitEmpty.close();
            await silentCtx.close();

            const checks = [
              defaultCtx.sinkId === "",
              explicitEmpty.sinkId === "",
              sinkInfo1 instanceof AudioSinkInfo,
              sinkInfo1.type === "none",
              sinkInfo1 === sinkInfo2,
              silentCtx.state === "closed",
              typeof offline.sinkId === "undefined",
              typeof offline.setSinkId === "undefined",
              typeof offline.onsinkchange === "undefined",
              AudioContext.prototype.setSinkId.length === 1,
            ];

            document.title = [checks.every(Boolean), ...syncErrors, ...asyncErrors, closedErr].join("|");
            """
        )
        #expect(
            title
                == [
                    "true",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                    "NotFoundError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                    "NotFoundError", "TypeError",
                    "InvalidStateError",
                ].joined(separator: "|")
        )
    }

    @Test func audioContextSetSinkIdRoutesDevicesFiresSinkchangeAndHonorsPolicy() async throws {
        let provider = TestAudioOutputProvider()
        let page = Page(
            html: """
                <script>
                (async () => {
                  const events = [];
                  const ctx = new AudioContext({ sinkId: "opaque-output" });
                  const initialSink = ctx.sinkId;
                  ctx.onsinkchange = () => {
                    const current = ctx.sinkId;
                    events.push("on:" + (typeof current === "string" ? current : current.type));
                  };
                  ctx.addEventListener("sinkchange", () => events.push("ev"));

                  // Re-selecting the same device is a no-op with no sinkchange event.
                  await ctx.setSinkId("opaque-output");
                  const afterSame = events.length;

                  await ctx.setSinkId({ type: "none" });
                  const isSilent = ctx.sinkId instanceof AudioSinkInfo && ctx.sinkId.type === "none";
                  await ctx.setSinkId({ type: "none" });
                  const afterSameSilent = events.length;

                  await ctx.setSinkId("");
                  const backToDefault = ctx.sinkId === "";

                  const missingErr = await ctx.setSinkId("unknown").catch(e => e.name);
                  const unchangedAfterErr = ctx.sinkId === "";

                  await ctx.setSinkId("opaque-output");
                  const finalSink = ctx.sinkId;
                  await ctx.close();

                  document.title = [
                    initialSink,
                    afterSame,
                    isSilent,
                    afterSameSilent,
                    backToDefault,
                    missingErr,
                    unchangedAfterErr,
                    finalSink,
                    events.join(","),
                  ].join("|");
                })().catch(error => { document.title = String(error); });
                </script>
                """,
            url: URL(string: "https://audio.example.test/")!
        )
        page.mediaCapture = provider
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await finishTasks(of: page, session: session)
        #expect(
            page.title
                == "opaque-output|0|true|2|true|NotFoundError|true|opaque-output|on:none,ev,on:,ev,on:opaque-output,ev"
        )
        #expect(provider.routedDeviceIDs == ["opaque-output", "opaque-output", "opaque-output"])
        #expect(page.diagnostics.isEmpty)

        // Permissions-Policy: speaker-selection=() blocks device IDs but allows "" and { type: "none" }.
        let blockedURL = URL(string: "https://audio.example.test/")!
        let blockedPage = Page(
            html: """
                <script>
                (async () => {
                  let ctorErr = "none";
                  try {
                    new AudioContext({ sinkId: "opaque-output" });
                  } catch (e) {
                    ctorErr = e.name;
                  }
                  const ctx = new AudioContext();
                  const setDeviceErr = await ctx.setSinkId("opaque-output").catch(e => e.name);
                  await ctx.setSinkId({ type: "none" });
                  const silentOk = ctx.sinkId instanceof AudioSinkInfo && ctx.sinkId.type === "none";
                  await ctx.setSinkId("");
                  const defaultOk = ctx.sinkId === "";
                  await ctx.close();
                  document.title = [ctorErr, setDeviceErr, silentOk, defaultOk].join("|");
                })().catch(error => { document.title = String(error); });
                </script>
                """,
            url: blockedURL
        )
        blockedPage.mediaCapture = provider
        defer { blockedPage.close() }
        try await blockedPage.prepare(
            response: Response(
                data: Data(),
                url: blockedURL,
                status: 200,
                mimeType: "text/html",
                headers: ["Permissions-Policy": ["speaker-selection=()"]]
            ),
            hintContainer: ClientHintPolicy(url: blockedURL, permissionsPolicy: [])
                .container(allow: nil, src: blockedURL),
            session: session,
            viewport: nil,
            screen: nil,
            network: DocumentNetwork(navigation: nil),
            timeOrigin: .now
        )
        try await finishTasks(of: blockedPage, session: session)
        #expect(blockedPage.title == "NotAllowedError|NotAllowedError|true|true")
        #expect(blockedPage.diagnostics.isEmpty)
    }
}

private final class TestAudioOutputProvider: @unchecked Sendable, ScriptMediaCaptureProvider,
    ScriptAudioOutputProvider
{
    let selected = ScriptAudioOutputDevice(
        deviceID: "opaque-output",
        groupID: "opaque-group",
        label: "Test output",
        routingID: "native-route"
    )
    private(set) var routedDeviceIDs: [String] = []

    func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
        "prompt"
    }

    func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
        -> [ScriptMediaDevice]
    {
        []
    }

    func requestPermission(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        completion: @escaping (Bool) -> Void
    ) {
        completion(false)
    }

    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String,
        source: (any ScriptMediaCaptureSource)?
    )] {
        []
    }

    func audioOutputs(for requester: ScriptMediaRequester) -> [ScriptAudioOutputDevice] { [selected] }

    func requestAudioOutput(
        for requester: ScriptMediaRequester,
        requestedDeviceID: String?,
        completion: @escaping @Sendable (Result<ScriptAudioOutputDevice, any Error>) -> Void
    ) {
        completion(.success(selected))
    }

    func routeAudioOutput(deviceID: String, requester: ScriptMediaRequester) throws -> String {
        guard deviceID == selected.deviceID else { throw ScriptAudioOutputError.notFound }
        routedDeviceIDs.append(deviceID)
        return selected.routingID
    }

    func revokeAudioOutputs(for requester: ScriptMediaRequester) {}
}

private final class TestAudioFrameSource: ScriptMediaRawFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]

    var audioSettings: ScriptAudioSettings? {
        .init(sampleRate: 48_000, sampleSize: 16, channelCount: 1, latency: 0.01)
    }

    var handlerCount: Int { lock.withLock { handlers.count } }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { handlers[id] = handler }
        return id
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: identifier) }
    }

    func deliver(_ frame: RTCTrackRawFrame) {
        let current = lock.withLock { Array(handlers.values) }
        for handler in current { handler(frame) }
    }

    func stop() { lock.withLock { handlers.removeAll() } }
}

private final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RTCTrackRawFrame] = []

    var frames: [RTCTrackRawFrame] { lock.withLock { values } }
    func append(_ frame: RTCTrackRawFrame) { lock.withLock { values.append(frame) } }
}

final class TestWebAudioOutput: @unchecked Sendable, DocumentWebAudioOutput {
    struct Frame: Sendable {
        let samples: [Float]
        let sampleRate: Double
        let channelCount: Int
    }

    private let lock = NSLock()
    private var values: [Frame] = []
    private var isMuted = false
    private var isPlaying = false
    private(set) var stopped = false

    var frames: [Frame] { lock.withLock { values } }
    var muted: Bool {
        get { lock.withLock { isMuted } }
        set { lock.withLock { isMuted = newValue } }
    }
    var playing: Bool { lock.withLock { isPlaying } }

    func setOutputDevice(_: String?) throws {}

    func enqueue(samples: [Float], sampleRate: Double, channelCount: Int) {
        lock.withLock {
            guard !stopped else { return }
            values.append(.init(samples: samples, sampleRate: sampleRate, channelCount: channelCount))
            isPlaying = true
        }
    }

    func finish() { lock.withLock { isPlaying = false } }

    func stop() {
        lock.withLock {
            stopped = true
            isPlaying = false
        }
    }
}
