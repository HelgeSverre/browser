# Upstream Web Platform Tests

Use this diagnostic runner to measure the Web engine across the full upstream
manifest. The pinned Swift tests remain the fast regression check.

## Run

From the repository root, use a clean copy of the trusted WPT revision.
WPT executes Python fixture handlers, so review changes to the pin before
running another revision. Keep the checkout and results under agent/output.

```sh
agent/qa/wpt/build
root="$PWD/agent/output/wpt-full"
manifest="$PWD/agent/output/wpt-manifest.json"
out="$PWD/agent/output/upstream-score"
git clone --no-checkout https://github.com/web-platform-tests/wpt.git "$root"
git -C "$root" checkout --detach 67800dc28b488f37022d30fcc34dec51121f2398
(cd "$root" && uv run --python 3.12 ./wpt manifest --no-download -p "$manifest")
cd agent/qa/wpt
uv run --locked --python 3.12 python run.py "$root" "$manifest" "$out" --jobs 4
uv run --locked --python 3.12 python summary.py "$manifest" "$out"
```

To smoke test first, append `--prefix /dom/nodes/` to the run command.
Repeat without the prefix to finish. Run only one controller per output
directory. Interrupt with Ctrl-C and rerun with the same worker, checkout,
manifest and controller. The signature checks the worker, manifest, controller,
reporter and driver scripts. It cannot detect edits to fixtures after
manifest generation.
The controller rejects a result log without its signature. Use a new output
directory after rebuilding. Workers recycle after 100 jobs to release retained
engine state. Each URL gets a new ephemeral session.
The controller enforces the manifest's normal or long timeout (10 or 60
seconds) plus one second for process communication and cleanup.

## Read the results

The controller shuffles manifest entries deterministically and appends one
record per entry to results.jsonl. The summary validates the entry ID, URL,
suite and counts before writing the searchable categories.html and categories.csv. Each suite has an ALL row and
one row per top-level WPT directory. Keep the suites separate.

- entries includes skips and pending jobs. attempted excludes both.
- success_pct divides successful pages by attempted pages, including errors,
  crashes and timeouts in the denominator.
- For testharness and Test262, PASS requires a successful, nonempty report
  with every subtest passing and no page diagnostics. FAIL indicates failed
  assertions. ERROR includes missing completion, loading and runtime errors.
  subtest_pct uses only reported assertions, including partial counts from
  harness errors. A page with no report contributes no assertions.
- Reference tests compare initial 800 × 600 software renders against direct
  references. A MATCH needs every `!=` reference to differ and, when `==`
  references exist, at least one to match. Comparisons are exact unless the
  manifest declares [fuzzy ranges](https://web-platform-tests.org/writing-tests/reftests.html#fuzzy-matching).
  A rule for the specific test, reference and relation takes precedence over the
  page default. For differences, both the maximum channel difference and the
  differing pixel count must lie inside their inclusive ranges. The pinned
  wptrunner accepts identical images when either range starts at zero.
  A matching solid test image is inconclusive (SOLID). There is no wait for
  async changes, chained references or font stabilization.
- Crash tests report LOADED for a clean initial load. Later crashes can be
  missed. CRASH indicates loss of the worker or its reporting channel.
- SKIP covers manual, visual, accessibility, print and WebDriver tests,
  JS shell variants and unsupported reference metadata such as malformed
  fuzzy ranges, viewport sizes and DPI overrides. PENDING counts
  entries with no record yet, including paths outside a prefix.

The controller starts upstream wptserve on two ephemeral HTTP ports at
`127.0.0.1` with a custom testharness reporter. Substitution fixtures can use
`{{host}}` with `{{ports[http][0]}}` for the primary origin and
`{{ports[http][1]}}` for a cross-origin frame. The controller passes the second
port to the worker in `BROWSER_WPT_ALTERNATE_PORT`. The engine session blocks
other origins.

For testharness entries marked `testdriver`, the vendor script queues two
actions in the top document.

- `test_driver.click(element)` checks for removed and covered targets before
  pressing through the pointer input path.
- `test_driver.send_keys(element, text)` focuses a text or number input or
  textarea and dispatches printable key presses and releases. The engine
  handles editing, including cancellation. A standalone WebDriver ArrowDown
  (U+E015) is supported on a select. The harness sends the key pair and
  leaves picker behavior to the engine. It rejects stale, disabled or
  read-only fields, focus changes between characters, control characters
  and other special key sequences.

Frame input and other testdriver actions are unsupported. HTTPS, alternate
hosts and WebSockets lack their normal environment. Pages that require them
may fail or pass for the wrong reason. Test262 here measures the WPT iframe
integration. Use the dedicated JavaScript harness for language conformance.
These measurements cannot be compared directly to wpt.fyi browser results.

## Check the tooling

```sh
agent/test WebPlatformTests SourceIndependenceTests
cd agent/qa/wpt
uv run --locked --python 3.12 ruff check .
uv run --locked --python 3.12 ruff format --check .
uv run --locked --python 3.12 python -m unittest
```
