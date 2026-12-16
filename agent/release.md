# macOS release

The [CI workflow](../.github/workflows/ci.yml) uses a debug build on macOS 26 Apple Silicon. A retry uses the Intel pool with an optimized build to keep the full conformance run within its time budget. Browser checks run serially so AppKit and Core Text initialization cannot compete with the Test262 runner. The pinned corpus runs in a separate step using the same build. The release path stays on Apple Silicon and verifies the pinned toolchain. The [release workflow](../.github/workflows/release.yml) selects Swift 6.4.3, runs optimized tests and checks code generation, then invokes the [acceptance suite](../Tools/Acceptance.swift). Both jobs verify the generated web specification and public suffix files.

## Offline checks and private inputs

Build the test executable with `swift build -c release --product Snapshot`. Run `swift Tools/Acceptance.swift` for the self-contained script and responsive CSS check. It verifies every pixel at two widths in software and on Metal when available. This check and the regular Swift tests need no captured sites.

Use `swift Tools/Acceptance.swift --sites` to include whole-site comparisons. Keep the two capture directories in ignored `agent/output/sites/`, or point `ACCEPTANCE_FIXTURES` at their parent to select them explicitly. The [plan](fixtures/acceptance.json) pins directory names, SHA-256 hashes of the local manifests, exact comparisons and additional viewport sizes. Each capture contains a `provenance.json` manifest, a sanitized source document, a static `index.html`, local assets and Chrome reference images. Keep each capture and all outputs out of Git.

The runner checks each manifest before trusting asset paths, sizes, document digests, reference pixels and viewport dimensions. It renders all requested viewports, writes differences under `agent/output/acceptance/` and returns status 3 for any required software mismatch. Missing inputs and unexpected hashes fail the run. The original Chrome host was macOS 15.6 arm64. Review OS and font drift when comparing newer runners.

## Tagged builds

A tag always requires the exact comparisons. To supply private inputs on GitHub-hosted runners, package the reviewed captures into one local archive with the two directories at its root.

```sh
COPYFILE_DISABLE=1 tar -czf agent/output/sites.tar.gz -C agent/output/sites homepage crescat
shasum -a 256 agent/output/sites.tar.gz
```

Keep the archive in approved private storage. Set the Actions secret `ACCEPTANCE_FIXTURES_URL` to a private HTTPS download URL and the Actions variable `ACCEPTANCE_FIXTURES_SHA256` to the lowercase archive digest. The runner checks the archive digest before extraction. Only visual results and the Acid report are uploaded as diagnostic artifacts. A manual dispatch runs verification without signing or publishing. With both settings absent, manual dispatch runs the self-contained checks and tags fail the site gate.

Push a tag matching `v` plus VERSION on main only when ready to distribute. The workflow checks ancestry, packages the tested executable and signs that artifact in a separate job. The publication job alone receives contents write access. Target Apple Silicon and bundle identifier `no.helgesverre.browser`. The signing identity is Developer ID Application for Liseth Solutions AS, team 9Z2L5FBZS3.

Use the same repository secret names as the Terminal and Launcher workflows. Supply these through GitHub Actions secret storage outside the checkout.

| Secret | Value |
| --- | --- |
| APPLE_APPLICATION_CERTIFICATE_BASE64 | Base64 Developer ID Application PKCS#12 |
| APPLE_APPLICATION_CERTIFICATE_PASSWORD | Its password |
| APPLE_NOTARY_KEY_BASE64 | Base64 App Store Connect API private key |
| APPLE_NOTARY_KEY_ID | Key ID |
| APPLE_NOTARY_ISSUER_ID | Issuer ID |

A local Keychain profile is local to the Mac. GitHub-hosted runners use a temporary signing keychain and the API key. Never commit signing material. Confirm notarization acceptance, stapling, Gatekeeper assessment and archive SHA-256 before distribution. Track first-run proof in [issue 11](https://github.com/HelgeSverre/browser/issues/11).
