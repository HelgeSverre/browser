import Foundation
import Networking
import Testing

@testable import Web

@Suite("Navigation API precommitHandler & NavigationPrecommitController")
struct NavigationPrecommitTests {
    private func run(_ script: String, url: String = "https://nav.example.test/start") async throws
        -> [String: Any]
    {
        let page = Page(
            html: """
                <!DOCTYPE html>
                <script>
                (async () => {
                  const data = await (async () => {
                    \(script)
                  })();
                  document.title = JSON.stringify({ ok: true, data });
                })().catch(e => {
                  document.title = JSON.stringify({
                    ok: false,
                    name: e && e.name,
                    message: e && e.message ? e.message : String(e),
                  });
                });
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
        #expect(page.diagnostics.isEmpty, Comment(rawValue: "diagnostics: \(page.diagnostics)"))
        let raw = try #require(page.title.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(envelope["ok"] as? Bool == true, Comment(rawValue: "script error: \(envelope)"))
        return try #require(envelope["data"] as? [String: Any])
    }

    @Test func deferredCommitMultipleOrderedHandlersAndTransitionCommitted() async throws {
        let data = try await run(
            """
            const log = [];
            let resolvePre1;
            let resolvePre2;
            let resolvePost;
            let capturedController = null;

            navigation.addEventListener('currententrychange', e => {
              log.push('change:' + e.navigationType + ':' + location.pathname);
            });
            navigation.addEventListener('navigatesuccess', () => {
              log.push('success:' + (navigation.transition === null));
            });

            // Register two separate intercept() calls on the same NavigateEvent.
            navigation.addEventListener('navigate', e => {
              e.intercept({
                precommitHandler(controller) {
                  capturedController = controller;
                  log.push('pre1:' + (controller instanceof NavigationPrecommitController) + ':' + location.pathname);
                  controller.addHandler(() => {
                    log.push('addedHandler:' + location.pathname);
                  });
                  return new Promise(r => { resolvePre1 = r; });
                },
                handler() {
                  log.push('post1:' + location.pathname);
                  return new Promise(r => { resolvePost = r; });
                },
                focusReset: 'manual',
                scroll: 'after-transition',
              });
              e.intercept({
                precommitHandler(controller) {
                  log.push('pre2:' + (controller === capturedController) + ':' + location.pathname);
                  return new Promise(r => { resolvePre2 = r; });
                },
                handler() {
                  log.push('post2:' + location.pathname);
                },
              });
            }, { once: true });

            const res = navigation.navigate('/target', { state: { v: 1 } });
            const transition = navigation.transition;

            // Before precommit handlers resolve: URL/history must NOT have updated yet.
            const beforeCommitPath = location.pathname;
            const beforeCommitEntries = navigation.entries().length;
            let committedResolvedEarly = false;
            res.committed.then(() => { committedResolvedEarly = true; });
            let transCommittedVal = 'pending';
            transition.committed.then(v => { transCommittedVal = String(v); });

            // Resolving only the first precommitHandler must NOT commit yet.
            resolvePre1();
            await Promise.resolve();
            await Promise.resolve();
            const pathAfterPre1 = location.pathname;
            const committedAfterPre1 = committedResolvedEarly;

            // Resolving the second precommitHandler commits history, fires currententrychange,
            // resolves committed promises, and runs post-commit handlers in order.
            resolvePre2();
            const committedEntry = await res.committed;
            const pathAfterCommit = location.pathname;
            const transitionStillLive = navigation.transition === transition;

            // Calling redirect/addHandler after commit must throw InvalidStateError.
            let postCommitRedirectErr = 'none';
            try { capturedController.redirect('/too-late'); } catch (e) { postCommitRedirectErr = e.name; }
            let postCommitAddErr = 'none';
            try { capturedController.addHandler(() => {}); } catch (e) { postCommitAddErr = e.name; }

            resolvePost();
            const [transFin, resFin] = await Promise.all([transition.finished, res.finished]);

            return {
              beforeCommitPath,
              beforeCommitEntries,
              pathAfterPre1,
              committedAfterPre1,
              pathAfterCommit,
              committedEntryURL: committedEntry.url,
              committedState: committedEntry.getState().v,
              transCommittedVal,
              transitionStillLive,
              postCommitRedirectErr,
              postCommitAddErr,
              transFinIsUndef: transFin === undefined,
              resFinSameEntry: resFin.id === committedEntry.id,
              finalTransitionNull: navigation.transition === null,
              log,
            };
            """
        )

        #expect(data["beforeCommitPath"] as? String == "/start")
        #expect(data["beforeCommitEntries"] as? Int == 1)
        #expect(data["pathAfterPre1"] as? String == "/start")
        #expect(data["committedAfterPre1"] as? Bool == false)
        #expect(data["pathAfterCommit"] as? String == "/target")
        #expect((data["committedEntryURL"] as? String)?.hasSuffix("/target") == true)
        #expect(data["committedState"] as? Int == 1)
        #expect(data["transCommittedVal"] as? String == "undefined")
        #expect(data["transitionStillLive"] as? Bool == true)
        #expect(data["postCommitRedirectErr"] as? String == "InvalidStateError")
        #expect(data["postCommitAddErr"] as? String == "InvalidStateError")
        #expect(data["transFinIsUndef"] as? Bool == true)
        #expect(data["resFinSameEntry"] as? Bool == true)
        #expect(data["finalTransitionNull"] as? Bool == true)
        #expect(
            data["log"] as? [String] == [
                "pre1:true:/start",
                "pre2:true:/start",
                "change:push:/target",
                "post1:/target",
                "post2:/target",
                "addedHandler:/target",
                "success:true",
            ]
        )
    }

    @Test func precommitControllerRedirectAndValidation() async throws {
        let data = try await run(
            """
            function errName(fn) {
              try { fn(); return 'none'; } catch (e) { return e.name; }
            }

            let destUrlAfterRedirect = null;
            let transTypeAfterRedirect = null;
            let redirectErrors = {};

            // 1. Redirect push -> replace with new URL and state
            navigation.addEventListener('navigate', e => {
              e.intercept({
                precommitHandler(controller) {
                  redirectErrors.missingUrl = errName(() => controller.redirect());
                  redirectErrors.crossOrigin = errName(() => controller.redirect('https://other.example.test/x'));
                  redirectErrors.badUrl = errName(() => controller.redirect('https://['));
                  redirectErrors.badHistory = errName(() => controller.redirect('/ok', { history: 'bogus' }));
                  redirectErrors.badState = errName(() => controller.redirect('/ok', { state: () => {} }));
                  redirectErrors.badOpts = errName(() => controller.redirect('/ok', 42));

                  controller.redirect('/final', { history: 'replace', state: { redirected: true } });
                  destUrlAfterRedirect = e.destination.url;
                  transTypeAfterRedirect = navigation.transition.navigationType;
                },
              });
            }, { once: true });

            const entry1 = await navigation.navigate('/initial', { history: 'push', state: { redirected: false } }).finished;
            const entriesAfterReplace = navigation.entries().length;

            // 2. Redirect on reload must throw InvalidStateError
            let reloadRedirectErr = 'none';
            navigation.addEventListener('navigate', e => {
              e.intercept({
                precommitHandler(controller) {
                  reloadRedirectErr = errName(() => controller.redirect('/nope'));
                },
              });
            }, { once: true });
            await navigation.reload().finished;

            // 3. Brand checks & non-constructibility
            const protoErrors = {
              ctor: errName(() => new NavigationPrecommitController()),
              redirectBrand: errName(() => NavigationPrecommitController.prototype.redirect.call({}, '/a')),
              addHandlerBrand: errName(() => NavigationPrecommitController.prototype.addHandler.call({}, () => {})),
              committedBrand: errName(() => Object.getOwnPropertyDescriptor(NavigationTransition.prototype, 'committed').get.call({})),
            };

            return {
              finalPath: location.pathname,
              finalState: entry1.getState().redirected,
              entriesAfterReplace,
              destUrlAfterRedirect,
              transTypeAfterRedirect,
              redirectErrors,
              reloadRedirectErr,
              protoErrors,
            };
            """
        )

        #expect(data["finalPath"] as? String == "/final")
        #expect(data["finalState"] as? Bool == true)
        #expect(data["entriesAfterReplace"] as? Int == 1)
        #expect((data["destUrlAfterRedirect"] as? String)?.hasSuffix("/final") == true)
        #expect(data["transTypeAfterRedirect"] as? String == "replace")
        #expect(data["reloadRedirectErr"] as? String == "InvalidStateError")

        let redirectErrors = try #require(data["redirectErrors"] as? [String: String])
        #expect(redirectErrors["missingUrl"] == "TypeError")
        #expect(redirectErrors["crossOrigin"] == "SecurityError")
        #expect(redirectErrors["badUrl"] == "SyntaxError")
        #expect(redirectErrors["badHistory"] == "TypeError")
        #expect(redirectErrors["badState"] == "DataCloneError")
        #expect(redirectErrors["badOpts"] == "TypeError")

        let protoErrors = try #require(data["protoErrors"] as? [String: String])
        #expect(protoErrors["ctor"] == "TypeError")
        #expect(protoErrors["redirectBrand"] == "TypeError")
        #expect(protoErrors["addHandlerBrand"] == "TypeError")
        #expect(protoErrors["committedBrand"] == "TypeError")
    }

    @Test func precommitRejectionAndSupersedingAbortWithoutMutatingHistory() async throws {
        let data = try await run(
            """
            const events = [];
            navigation.addEventListener('currententrychange', () => events.push('change'));
            navigation.addEventListener('navigateerror', () => events.push('error'));
            navigation.addEventListener('navigatesuccess', () => events.push('success'));

            // 1. Rejected async precommitHandler leaves history untouched and skips post-commit handler
            let postRanOnReject = false;
            let signalAbortedOnReject = false;
            navigation.addEventListener('navigate', e => {
              e.signal.addEventListener('abort', () => { signalAbortedOnReject = true; });
              e.intercept({
                precommitHandler: () => Promise.reject(new RangeError('precommit-failed')),
                handler: () => { postRanOnReject = true; },
              });
            }, { once: true });

            const r1 = navigation.navigate('/should-not-commit');
            const t1 = navigation.transition;
            const [r1CommErr, r1FinErr, t1CommErr, t1FinErr] = await Promise.all([
              r1.committed.catch(e => e.name + ':' + e.message),
              r1.finished.catch(e => e.name + ':' + e.message),
              t1.committed.catch(e => e.name + ':' + e.message),
              t1.finished.catch(e => e.name + ':' + e.message),
            ]);
            const pathAfterReject = location.pathname;
            const entriesAfterReject = navigation.entries().length;

            // 2. Superseding navigation during precommit aborts first without mutating history
            let resolveStalePrecommit;
            let stalePostRan = false;
            let staleController = null;
            navigation.addEventListener('navigate', e => {
              if (e.destination.url.endsWith('/superseded')) {
                e.intercept({
                  precommitHandler(controller) {
                    staleController = controller;
                    return new Promise(r => { resolveStalePrecommit = r; });
                  },
                  handler: () => { stalePostRan = true; },
                });
              } else {
                e.intercept({
                  precommitHandler: () => Promise.resolve(),
                });
              }
            });

            const rStale = navigation.navigate('/superseded');
            const tStale = navigation.transition;

            const rWinner = navigation.navigate('/winner');
            const [staleCommErr, staleFinErr, tStaleCommErr] = await Promise.all([
              rStale.committed.catch(e => e.name),
              rStale.finished.catch(e => e.name),
              tStale.committed.catch(e => e.name),
            ]);

            // Late resolution and redirect on aborted controller must have no effect / throw InvalidStateError
            let abortedRedirectErr = 'none';
            try { staleController.redirect('/ghost'); } catch (e) { abortedRedirectErr = e.name; }
            resolveStalePrecommit();
            await rWinner.finished;

            return {
              r1CommErr,
              r1FinErr,
              t1CommErr,
              t1FinErr,
              postRanOnReject,
              signalAbortedOnReject,
              pathAfterReject,
              entriesAfterReject,
              staleCommErr,
              staleFinErr,
              tStaleCommErr,
              stalePostRan,
              abortedRedirectErr,
              finalPath: location.pathname,
              finalEntries: navigation.entries().map(e => new URL(e.url).pathname),
              events,
            };
            """
        )

        #expect(data["r1CommErr"] as? String == "RangeError:precommit-failed")
        #expect(data["r1FinErr"] as? String == "RangeError:precommit-failed")
        #expect(data["t1CommErr"] as? String == "RangeError:precommit-failed")
        #expect(data["t1FinErr"] as? String == "RangeError:precommit-failed")
        #expect(data["postRanOnReject"] as? Bool == false)
        #expect(data["signalAbortedOnReject"] as? Bool == true)
        #expect(data["pathAfterReject"] as? String == "/start")
        #expect(data["entriesAfterReject"] as? Int == 1)
        #expect(data["staleCommErr"] as? String == "AbortError")
        #expect(data["staleFinErr"] as? String == "AbortError")
        #expect(data["tStaleCommErr"] as? String == "AbortError")
        #expect(data["stalePostRan"] as? Bool == false)
        #expect(data["abortedRedirectErr"] as? String == "InvalidStateError")
        #expect(data["finalPath"] as? String == "/winner")
        #expect(data["finalEntries"] as? [String] == ["/start", "/winner"])
        #expect(data["events"] as? [String] == ["error", "error", "change", "success"])
    }

    @Test func interceptValidationRejectsNonCancelableEventsAndInvalidOptions() async throws {
        let data = try await run(
            """
            function errName(fn) {
              try { fn(); return 'none'; } catch (e) { return e.name; }
            }

            let capturedDest = null;
            let capturedSignal = null;
            let optionErrors = {};
            navigation.addEventListener('navigate', e => {
              capturedDest = e.destination;
              capturedSignal = e.signal;
              optionErrors.badPrecommit = errName(() => e.intercept({ precommitHandler: 123 }));
              optionErrors.badHandler = errName(() => e.intercept({ handler: 'no' }));
              optionErrors.badFocus = errName(() => e.intercept({ focusReset: 'invalid' }));
              optionErrors.badScroll = errName(() => e.intercept({ scroll: 'invalid' }));
              optionErrors.badOptions = errName(() => e.intercept(42));
              e.preventDefault();
              optionErrors.afterPreventDefault = errName(() => e.intercept({ precommitHandler: () => {} }));
            }, { once: true });

            const r = navigation.navigate('/check');
            r.committed.catch(() => {});
            await r.finished.catch(() => {});

            // Constructed non-cancelable NavigateEvent throws InvalidStateError on intercept({ precommitHandler })
            const nonCancelable = new NavigateEvent('navigate', {
              cancelable: false,
              canIntercept: true,
              destination: capturedDest,
              signal: capturedSignal,
            });
            const nonCancelableErr = errName(() => nonCancelable.intercept({ precommitHandler: () => {} }));

            return {
              optionErrors,
              nonCancelableErr,
            };
            """
        )

        let optionErrors = try #require(data["optionErrors"] as? [String: String])
        #expect(optionErrors["badPrecommit"] == "TypeError")
        #expect(optionErrors["badHandler"] == "TypeError")
        #expect(optionErrors["badFocus"] == "TypeError")
        #expect(optionErrors["badScroll"] == "TypeError")
        #expect(optionErrors["badOptions"] == "TypeError")
        #expect(optionErrors["afterPreventDefault"] == "InvalidStateError")
        #expect(data["nonCancelableErr"] as? String == "InvalidStateError")
    }
}
