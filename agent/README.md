# Engineering notes

Work from a [GitHub issue](https://github.com/HelgeSverre/browser/issues) with an area label, milestone, acceptance check and owner. Coordinate on [Browser](https://github.com/users/HelgeSverre/projects/3). Keep one owner per file during parallel work. Declare shared interfaces before dependent tasks. The integrator owns Package.swift and resolves interface changes. Update the issue with the test command, observed result and remaining limitations. Keep the root justfile small and user-facing.

* [Research synthesis](research/README.md) links the individual reports.
* [Pinned inputs](specs) carry source links, notices and checksums. Preserve upstream bytes. Review changes to generator inputs and output together.
* [Reference fixtures](fixtures) belong exclusively to tests. Never load reference pixels, recorded Chrome geometry, or site-specific layout rules into the browser.
* [Release procedure](release.md) covers tag checks and signing.

## Regression protocol

1. Minimize a failure to HTML, CSS or JavaScript. Add a focused Swift test in the owning layer.
2. Run the focused tests, then the complete suite. Verify generated files independently.
3. Compare the fixture with and without Metal. Save diagnostics in ignored `agent/output/`. Preserve the reference and provenance during implementation changes.
4. Check the live page separately. Record deployment drift, missing resources and unsupported script syntax separately from RGBA counts.

## Website sequence

On 2026-12-15 [Crescat](https://crescat.io/) delivered server HTML with 93 inline SVG elements, 33 images, two videos, two iframes and a module entry point. [Sema](https://sema-lang.com/) delivered four preformatted samples and two stylesheets with compound link relations. The [playground](https://sema.run/) loads a [module entry](https://sema.run/dist/app.js) importing the Wasm glue and starting a module worker. Recheck live resources before pinning. Only the first site's static reference is currently a release gate.
