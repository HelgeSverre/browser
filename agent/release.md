# macOS release

The [CI workflow](../.github/workflows/ci.yml) uses the runner's bundled compiler for fast tests. The [release workflow](../.github/workflows/release.yml) selects Swift 6.4.3, runs optimized tests and checks code generation, then invokes the [acceptance suite](../Tools/Acceptance.swift). This checks asset hashes, script-driven painting, multiple viewports and a strict desktop comparison. A manual dispatch runs verification only. The gate currently blocks releases until visual parity. The reference host is macOS 15.6 arm64, so review font or OS drift on newer runners before claiming equivalence.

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
