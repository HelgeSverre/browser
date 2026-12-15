# Web Platform Tests research

Research date: 2026-12-15

## System overview

🟢 [Web Platform Tests (WPT)](https://web-platform-tests.org/) is the shared cross-browser test suite for Web-platform specifications. Its repository is the canonical source and its results service, [wpt.fyi](https://wpt.fyi/), records browser results. It is the appropriate upstream conformance corpus, while this project needs a small Swift runner and a deliberately selected, pinned subset during early development.

WPT is BSD 3-Clause licensed. Preserve its notices when test files or helper code are vendored. The full suite needs a multi-origin HTTP/HTTPS/WebSocket fixture environment, so it must remain outside the pull-request fast path until the browser supports those features.

## Glossary

| WPT term | Browser-project meaning | Evidence |
| --- | --- | --- |
| `testharness.js` | JavaScript assertions reported from a test page | [WPT testharness guide](https://web-platform-tests.org/writing-tests/testharness.html) |
| reftest | A test/reference pair with pixel equality or inequality | [WPT reftest guide](https://web-platform-tests.org/writing-tests/reftests.html) |
| visual test | Platform-specific screenshot assessment | [test types](https://web-platform-tests.org/writing-tests/) |
| crashtest | Page load that passes when it completes safely | [test types](https://web-platform-tests.org/writing-tests/) |
| manifest | Canonical WPT inventory of test paths and types | [custom runner guidance](https://web-platform-tests.org/running-tests/custom-runner.html) |
| `META.yml` | Out-of-band test metadata | [suite layout](https://web-platform-tests.org/test-suite-design.html) |
| `reftest-wait` | Opt-in delayed capture protocol for a changed DOM | [reftest timing](https://web-platform-tests.org/writing-tests/reftests.html) |

## Test data model

🟢 The suite’s filesystem is mostly specification-centred. Directories map to a specification and, for larger specifications, nested heading identifiers. `META.yml` and `WEB_FEATURES.yml` add metadata. Resources live in shared top-level directories.

```mermaid
erDiagram
    SPECIFICATION ||--o{ TEST : groups
    TEST ||--o| METADATA : annotated_by
    TEST ||--o{ RESOURCE : loads
    REFTEST ||--|{ REFERENCE : asserts_match_or_mismatch
    TESTHARNESS ||--o{ ASSERTION : reports
    RUN ||--o{ RESULT : produces
    RESULT }o--|| TEST : identifies
```

🟡 A native runner can model the relevant subset with these immutable Swift values.

```swift
enum WPTTestKind: Sendable { case harness, reftest, crashtest, visual }
enum RefRelation: Sendable { case match, mismatch }

struct WPTTest: Sendable {
    let path: String
    let kind: WPTTestKind
    let metadata: WPTMetadata
}

struct ReftestExpectation: Sendable {
    let relation: RefRelation
    let referenceURL: URL
}

struct WPTResult: Sendable {
    let test: WPTTest
    let status: WPTStatus
    let diagnostics: [String]
}
```

The exact WPT manifest syntax and precedence must not be reimplemented from memory. WPT calls its own manifest tool canonical because edge behaviour has accumulated beyond the public documentation. Use its manifest output in tooling, then turn it into a checked-in compact JSON selection only when a test subset is promoted to CI.

## Workflows

### Fast pull-request conformance

🟢 WPT distinguishes API harness tests, rendering tests, and crash tests. The following pipeline retains that boundary while keeping ordinary CI fast.

```mermaid
flowchart LR
    A[Curated pinned WPT files] --> B[Swift WPT manifest adapter]
    B --> C[Local origin fixture server]
    C --> D[Browser process]
    D --> E{test kind}
    E -->|testharness| F[collect structured report]
    E -->|reftest| G[capture test and reference]
    E -->|crashtest| H[verify completion]
    F --> I[JUnit and JSON result]
    G --> I
    H --> I
```

1. Pin an upstream WPT revision in `agent/specs/wpt/REVISION` when adding the vendor workflow.
2. Use upstream `wpt manifest` to select paths. Do not scan source paths independently.
3. Start a controlled local test server. WPT documents HTTP, HTTPS, and WebSocket endpoints, plus host aliases, as requirements for broad coverage.
4. Launch the app with deterministic viewport, scale factor, locale, time zone, reduced-motion, and font fixture settings.
5. For harness tests, receive assertion result messages through a small internal testing bridge. The bridge belongs in the app test build, never in production Web APIs.
6. For reftests, honour `load`, web-font completion and pending paint. Honor `reftest-wait` and `TestRendered` before capture.
7. Store only status, diagnostics, content hashes and failure images in CI artifacts.

### Release validation

🟡 Run broader curated domains after merge and a larger suite before tags. This needs the networking, security and automation features that the relevant WPT tests exercise. Publish a machine-readable dashboard input and maintain per-test expected failures with an issue URL, owner and expiry review date. Do not compare WPT screenshots across platforms. Reftests compare outputs within the same deterministic run.

## Recommendations

### Adopt WPT as a versioned external conformance input

🟢 Adopt a pinned revision, a documented selection manifest, and an updater that produces a reviewable diff. WPT is designed for independent implementations, and its license permits redistribution with notices. Do not claim “fully spec compliant” from an unbounded test count. Publish coverage by specification and result category instead.

### Build a small Swift-native runner before broad WPT adoption

🟢 Upstream documentation says custom runners should use `wpt manifest` because correct enumeration is more complex than the documentation records. Reuse the upstream enumerator in developer and scheduled workflows. The Swift runner should only execute the narrowed, already classified set. This keeps app code pure Swift without taking responsibility for WPT’s evolving Python developer toolchain.

### Separate behavior, rendering, and safety gates

🟢 Use `testharness.js` for DOM and Web API behavior, reftests for layout and painting, and crash tests for parser and layout safety. WPT’s own documentation makes the same division. Add an internal native unit-test layer below it for parser state transitions, selector matching, style cascade, layout tree construction, display-list generation and JavaScript semantics.

### Establish the helgesver.re oracle independently

🟢 Chrome screenshots are product-regression reference images, whereas WPT reftests establish properties. Capture Chrome and this browser under the same viewport, backing scale, color profile, font set, animation state and network archive. A pixel result then identifies a target discrepancy without confusing Chromium behaviour with a Web standard.

## Strengths and limitations

| Area | Assessment | Confidence |
| --- | --- | --- |
| Cross-engine behavioral coverage | Strong, purpose-built shared corpus | 🟢 |
| CSS layout verification | Strong through reftests, assuming deterministic fonts and capture | 🟢 |
| Exact Chrome compatibility | Helpful evidence, insufficient as sole oracle | 🟢 |
| Native runner integration | Supported conceptually, implementation work remains | 🟢 |
| Full suite on early CI | Too costly and requires features the first milestone lacks | 🟡 |
| Pixel equivalence to Chrome for arbitrary sites | Unknown until environment is pinned and site inventory is measured | 🔴 |

## Sources

- [WPT documentation home](https://web-platform-tests.org/)
- [WPT repository](https://github.com/web-platform-tests/wpt)
- [Test suite design](https://web-platform-tests.org/test-suite-design.html)
- [Test types and authoring](https://web-platform-tests.org/writing-tests/)
- [Reftest semantics and capture protocol](https://web-platform-tests.org/writing-tests/reftests.html)
- [Testharness usage](https://web-platform-tests.org/writing-tests/testharness.html)
- [Local runner environment](https://web-platform-tests.org/running-tests/from-local-system.html)
- [Custom runner guidance](https://web-platform-tests.org/running-tests/custom-runner.html)
- [BSD 3-Clause license](https://github.com/web-platform-tests/wpt/blob/master/LICENSE.md)
