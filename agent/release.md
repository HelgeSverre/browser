# macOS release

Only version tags start automated test runs while per-commit checks are paused. The Release workflow runs the full suite on each candidate or stable tag. Use `gh workflow run ci.yml --ref main` for a manual test run without signing. Keep the separate Release dispatch for signing trials.

The [CI workflow](../.github/workflows/ci.yml) uses a debug build on macOS 26 Apple Silicon. A retry uses the Intel pool with an optimized build to keep the full conformance run within its time budget. Browser checks run serially so AppKit and Core Text initialization cannot compete with the Test262 runner. The pinned corpus runs in a separate step using the same build. The release path stays on Apple Silicon and builds with the newest released Swift. The [release workflow](../.github/workflows/release.yml) installs the swift.org toolchain named in `.swift-version`, checks the package signature and the selected compiler, runs optimized tests and checks code generation, then invokes the [acceptance suite](../Tools/Acceptance.swift). Last it starts the bundled app and drives it through [remote control](../Tools/RemoteControl.sh), with windows and headless. Both jobs verify the generated web specification and public suffix files.

## Offline checks and private inputs

Build the test executable with `swift build -c release --product Snapshot`. Run `swift Tools/Acceptance.swift` for the self-contained script and responsive CSS check. It verifies every pixel at two widths in software and on Metal when available. This check and the regular Swift tests need no captured sites.

Use `swift Tools/Acceptance.swift --sites` to include whole-site comparisons. Keep the two capture directories in ignored `agent/output/sites/`, or point `ACCEPTANCE_FIXTURES` at their parent to select them explicitly. The [plan](fixtures/acceptance.json) pins directory names, SHA-256 hashes of the local manifests, exact comparisons and additional viewport sizes. Each capture contains a `provenance.json` manifest, a sanitized source document, a static `index.html`, local assets and Chrome reference images. Keep each capture and all outputs out of Git.

The runner checks each manifest before trusting asset paths, sizes, document digests, reference pixels and viewport dimensions. It renders all requested viewports, writes differences under `agent/output/acceptance/` and returns status 3 for any required software mismatch. Missing inputs and unexpected hashes fail the run. The original Chrome host was macOS 15.6 arm64. Review OS and font drift when comparing newer runners.

## Tagged builds

An annotated source candidate such as `v0.1.0-rc.1` must point to a commit on main and use the version in `VERSION`. The workflow runs optimized tests, generated-file checks, self-contained visual checks, bundle verification and the remote control check. It skips private inputs, distribution archives, signing and publication. Increase the candidate number for another attempt.

Stable tags require the exact comparisons. To supply private inputs on GitHub-hosted runners, package the reviewed captures into one local archive with the two directories at its root.

```sh
COPYFILE_DISABLE=1 tar -czf agent/output/sites.tar.gz -C agent/output/sites homepage crescat
shasum -a 256 agent/output/sites.tar.gz
```

Keep the archive in approved private storage. Set the Actions secret `ACCEPTANCE_FIXTURES_URL` to a private HTTPS download URL and the Actions variable `ACCEPTANCE_FIXTURES_SHA256` to the lowercase archive digest. The runner checks the archive digest before extraction. Only visual results and the Acid report are uploaded as diagnostic artifacts. A manual dispatch runs verification, then signs and notarizes the tested executable as a trial. It uploads the ZIP and checksums as the `signed` workflow artifact and publishes nothing. With both settings absent, manual dispatch runs the self-contained checks and stable tags fail the site gate.

Push a tag matching `v` plus VERSION on main only when ready to distribute. The workflow checks ancestry, packages the tested executable and signs that artifact in a separate job. The publication job alone receives contents write access. Target Apple Silicon and bundle identifier `no.helgesverre.browser`. The signing identity is Developer ID Application for Liseth Solutions AS, team 9Z2L5FBZS3.

Use the same repository secret names as the Terminal and Launcher workflows. Supply these through GitHub Actions secret storage outside the checkout.

| Secret | Value |
| --- | --- |
| APPLE_APPLICATION_CERTIFICATE_BASE64 | Base64 Developer ID Application PKCS#12 |
| APPLE_APPLICATION_CERTIFICATE_PASSWORD | Its password |
| APPLE_NOTARY_KEY_BASE64 | Base64 App Store Connect API private key |
| APPLE_NOTARY_KEY_ID | Key ID |
| APPLE_NOTARY_ISSUER_ID | Issuer ID |

GitHub-hosted runners import the certificate and a notary profile into a temporary keychain, which the job deletes afterward. Recovery copies of the certificate and API key are in the Personal 1Password vault, under Sourcefour Release Signing and Terminal Release Signing. Never commit signing material. Confirm notarization acceptance, stapling, Gatekeeper assessment and archive SHA-256 before distribution. Track first-run proof in [issue 11](https://github.com/HelgeSverre/browser/issues/11).

## Signing locally and in CI

[Tools/release.sh](../Tools/release.sh) signs a copy of `dist/Browser.app` with the hardened runtime, submits it to Apple, staples the ticket, checks it with Gatekeeper and writes the ZIP and `SHA256SUMS` in `dist/release/`. The workflow and the local recipes run the same script.

```sh
just release-status  # Show the Developer ID identity and recent notary submissions
just package         # Build and sign, without notarization
just release         # Build, sign, notarize, staple and check with Gatekeeper
gh workflow run release.yml --ref main  # The same in CI, without publishing
```

The script picks the only Developer ID Application identity in the keychain, or `APPLE_APPLICATION_SIGNING_IDENTITY`. The notary profile comes from `APPLE_NOTARY_PROFILE`, or `notaryProfile` in `~/.config/terminal/release.json`, which the Terminal and Launcher releases also use. `APPLE_SIGNING_KEYCHAIN` selects another keychain. Create a profile on a new Mac using `xcrun notarytool store-credentials`.
