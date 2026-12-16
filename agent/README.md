# Engineering notes

Work from a [GitHub issue](https://github.com/HelgeSverre/browser/issues) with an area label, milestone, acceptance check and owner. Coordinate on [Browser](https://github.com/users/HelgeSverre/projects/3). Keep one owner per file during parallel work. Declare shared interfaces before dependent tasks. The integrator owns Package.swift and resolves interface changes. Update the issue with the test command, observed result and remaining limitations. Keep the root justfile small and user-facing.

* [Research synthesis](research/README.md) links the individual reports.
* [Pinned inputs](specs) carry source links, notices and checksums. Preserve upstream bytes. Review changes to generator inputs and output together.
* Keep website captures and their assets outside Git. Place local comparisons in ignored `agent/output/sites/` or set `ACCEPTANCE_FIXTURES`. The [comparison plan](fixtures/acceptance.json) pins only metadata and manifest hashes. Use tiny self-authored, single-file examples for regressions. Never load reference pixels, recorded Chrome geometry or site-specific rules into the browser.
* [Release procedure](release.md) covers tag checks and signing.

## Regression protocol

1. Isolate the failing standard or interoperable behavior in minimal, unrelated input. Reproduce it before the fix. Follow the [test policy](../AGENTS.md#keep-regression-tests-small-and-behavioral).
2. Check existing coverage first. Prefer extending or combining cases in the owning layer. Keep a new regression only when it catches a distinct failure. Assert a meaningful observable result and try a different input.
3. Run the focused tests, then the complete suite. Verify generated files independently.
4. Compare locally available captures separately with and without Metal. Keep the references, provenance and all diagnostic experiments in ignored `agent/output/`. See the [comparison procedure](release.md).
5. Check the live page separately. Record deployment drift, missing resources and unsupported script syntax separately from RGBA counts.

## Website sequence

On 2026-12-15 [Crescat](https://crescat.io/) delivered server HTML with 93 inline SVG elements, 33 images, two videos, two iframes and a module entry point. [Sema](https://sema-lang.com/) delivered four preformatted samples and two stylesheets with compound link relations. The [playground](https://sema.run/) loads a [module entry](https://sema.run/dist/app.js) importing the Wasm glue and starting a module worker. Recheck live resources before pinning. Only the first site's static reference is currently a release gate.
