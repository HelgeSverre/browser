import Foundation
import Networking
import Testing

@testable import Web

@Suite("NavigationTransition & NavigationActivation")
struct NavigationTransitionTests {
    private func run(_ script: String, url: String = "https://nav.example.test/start") async throws -> String
    {
        let page = Page(
            html: """
                <!DOCTYPE html>
                <script>
                (async () => {
                  \(script)
                })().catch(e => { document.title = 'ERR:' + e.name + ':' + e.message; });
                </script>
                """,
            url: URL(string: url)!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let deadline = ContinuousClock.now + .seconds(10)
        while page.nextTaskDeadline != nil, .now < deadline {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func interfacesBrandChecksAndInitialActivation() async throws {
        let title = try await run(
            """
            function errName(fn) {
              try { fn(); return 'none'; } catch (e) { return e.name; }
            }

            const activation = navigation.activation;
            const initialEntry = navigation.currentEntry;

            const getter = (ctor, name) => Object.getOwnPropertyDescriptor(ctor.prototype, name).get;
            const errors = [
              errName(() => new NavigationTransition()),
              errName(() => new NavigationActivation()),
              errName(() => getter(NavigationTransition, 'navigationType').call({})),
              errName(() => getter(NavigationTransition, 'from').call({})),
              errName(() => getter(NavigationTransition, 'finished').call({})),
              errName(() => getter(NavigationActivation, 'from').call({})),
              errName(() => getter(NavigationActivation, 'entry').call({})),
              errName(() => getter(NavigationActivation, 'navigationType').call({})),
              errName(() => getter(Navigation, 'activation').call({})),
              errName(() => getter(Navigation, 'transition').call({})),
            ];

            // Same-document navigation does not replace document's initial navigation.activation.
            navigation.addEventListener('navigate', e => e.intercept(), { once: true });
            await navigation.navigate('/next').finished;

            const checks = [
              typeof NavigationTransition === 'function',
              typeof NavigationActivation === 'function',
              activation instanceof NavigationActivation,
              navigation.activation === activation,
              activation.from === null,
              activation.entry instanceof NavigationHistoryEntry,
              activation.entry.id === initialEntry.id,
              activation.entry.url === 'https://nav.example.test/start',
              activation.navigationType === 'push',
              navigation.currentEntry.url === 'https://nav.example.test/next',
              navigation.activation.entry.url === 'https://nav.example.test/start',
              navigation.transition === null,
            ];

            document.title = [checks.every(Boolean), ...errors].join('|');
            """
        )
        #expect(
            title
                == [
                    "true",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
    }

    @Test func transitionIsLiveDuringAsyncHandlerAndClearsOnSettleAndFailure() async throws {
        let title = try await run(
            """
            const log = [];
            let resolveFirst;
            let rejectSecond;

            navigation.addEventListener('currententrychange', () => {
              const t = navigation.transition;
              log.push('change:' + (t instanceof NavigationTransition) + ':' + t?.navigationType);
            });
            navigation.addEventListener('navigatesuccess', () => {
              log.push('success:' + (navigation.transition === null));
            });
            navigation.addEventListener('navigateerror', () => {
              log.push('error:' + (navigation.transition === null));
            });

            // 1. Successful async push navigation.
            navigation.addEventListener('navigate', e => {
              e.intercept({
                handler() {
                  log.push('handler1:' + (navigation.transition instanceof NavigationTransition));
                  return new Promise(r => { resolveFirst = r; });
                },
              });
            }, { once: true });

            const startEntry = navigation.currentEntry;
            const r1 = navigation.navigate('/step1');
            const t1 = navigation.transition;
            const liveChecks = [
              t1 instanceof NavigationTransition,
              t1.navigationType === 'push',
              t1.from instanceof NavigationHistoryEntry,
              t1.from.id === startEntry.id,
              t1.finished instanceof Promise,
            ];

            resolveFirst('ignored-return');
            const [t1Val, r1Entry] = await Promise.all([t1.finished, r1.finished]);
            const afterSuccess = [
              t1Val === undefined,
              r1Entry instanceof NavigationHistoryEntry && r1Entry.url.endsWith('/step1'),
              navigation.transition === null,
            ];

            // 2. Rejected async replace navigation.
            navigation.addEventListener('navigate', e => {
              e.intercept({
                handler() {
                  return new Promise((_, rej) => { rejectSecond = rej; });
                },
              });
            }, { once: true });

            const r2 = navigation.navigate('/step2', { history: 'replace' });
            const t2 = navigation.transition;
            const replaceLive = t2 !== null && t2.navigationType === 'replace' &&
              t2.from.url.endsWith('/step1');

            rejectSecond(new RangeError('boom'));
            const t2Err = await t2.finished.catch(e => e.name + ':' + e.message);
            const r2Err = await r2.finished.catch(e => e.name + ':' + e.message);
            const afterFail = navigation.transition === null;

            // 3. Synchronous throw in handler clears transition and rejects finished.
            navigation.addEventListener('navigate', e => {
              e.intercept({
                handler() {
                  log.push('syncThrow:' + (navigation.transition !== null));
                  throw new TypeError('sync-fail');
                },
              });
            }, { once: true });
            const r3 = navigation.reload();
            const r3Err = await r3.finished.catch(e => e.name + ':' + e.message);
            const afterSyncThrow = navigation.transition === null;

            document.title = [
              liveChecks.every(Boolean),
              afterSuccess.every(Boolean),
              replaceLive,
              t2Err,
              r2Err,
              afterFail,
              r3Err,
              afterSyncThrow,
              log.join(','),
            ].join('|');
            """
        )
        #expect(
            title
                == [
                    "true", "true", "true",
                    "RangeError:boom", "RangeError:boom", "true",
                    "TypeError:sync-fail", "true",
                    "change:true:push,handler1:true,success:true,change:true:replace,error:true,change:true:reload,syncThrow:true,error:true",
                ].joined(separator: "|")
        )
    }

    @Test func newNavigationAbortsOngoingTransitionCleanly() async throws {
        let title = try await run(
            """
            let resolveStale;
            let resolveSecond;
            const signals = [];

            navigation.addEventListener('navigate', e => {
              signals.push(e.signal);
              if (e.destination.url.endsWith('/first')) {
                e.intercept({ handler: () => new Promise(r => { resolveStale = r; }) });
              } else {
                e.intercept({ handler: () => new Promise(r => { resolveSecond = r; }) });
              }
            });

            const r1 = navigation.navigate('/first');
            const t1 = navigation.transition;

            const r2 = navigation.navigate('/second');
            const t2 = navigation.transition;

            const t1Abort = await t1.finished.catch(e => e.name);
            const r1Abort = await r1.finished.catch(e => e.name);
            const midChecks = [
              signals[0].aborted === true,
              signals[1].aborted === false,
              navigation.transition === t2,
              t2 !== t1 && t2.from.url.endsWith('/first'),
            ];

            // Resolving the aborted first handler must not clear or settle the second transition.
            resolveStale();
            await Promise.resolve();
            const stillLive = navigation.transition === t2;

            resolveSecond();
            const t2Val = await t2.finished;
            const r2Entry = await r2.finished;

            document.title = [
              t1Abort,
              r1Abort,
              midChecks.every(Boolean),
              stillLive,
              t2Val === undefined,
              r2Entry.url.endsWith('/second'),
              navigation.transition === null,
            ].join('|');
            """
        )
        #expect(title == "AbortError|AbortError|true|true|true|true|true")
    }

    @Test func activationPopulatesFromForSameOriginAndNullForCrossOrigin() async throws {
        // Same-origin previous entry populates activation.from.
        let sameOriginLocation = DocumentLocation(url: URL(string: "https://nav.example.test/page1")!)
        sameOriginLocation.history.commit(URL(string: "https://nav.example.test/page2")!)
        let page1 = Page(
            html: """
                <script>
                const a = navigation.activation;
                document.title = [
                  a instanceof NavigationActivation,
                  a.navigationType,
                  a.from !== null && a.from.url === 'https://nav.example.test/page1',
                  a.from !== null && a.from.sameDocument === false,
                  a.entry.url === 'https://nav.example.test/page2',
                  a.entry.sameDocument === true,
                ].join('|');
                </script>
                """,
            url: URL(string: "https://nav.example.test/page2")!
        )
        page1.location.history = sameOriginLocation.history
        defer { page1.close() }
        try await page1.prepare(session: BrowserSession())
        #expect(page1.title == "true|push|true|true|true|true")
        #expect(page1.diagnostics.isEmpty)

        // Cross-origin previous entry keeps activation.from null.
        let crossOriginLocation = DocumentLocation(url: URL(string: "https://other.example.test/start")!)
        crossOriginLocation.history.commit(URL(string: "https://nav.example.test/dest")!)
        let page2 = Page(
            html: """
                <script>
                const a = navigation.activation;
                document.title = [
                  a instanceof NavigationActivation,
                  a.from === null,
                  a.entry.url === 'https://nav.example.test/dest',
                ].join('|');
                </script>
                """,
            url: URL(string: "https://nav.example.test/dest")!
        )
        page2.location.history = crossOriginLocation.history
        defer { page2.close() }
        try await page2.prepare(session: BrowserSession())
        #expect(page2.title == "true|true|true")
        #expect(page2.diagnostics.isEmpty)
    }
}
