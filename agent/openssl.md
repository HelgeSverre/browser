# OpenSSL for WebRTC

The WebRTC DTLS provider is the only Browser component that uses OpenSSL. Its C
adapter lives in `Sources/CWebRTCDTLS/`. Swift owns ICE, SCTP, DCEP, SDP and the
browser-facing APIs. The app links static OpenSSL archives, so installing
Browser does not require a separate OpenSSL installation.

The pinned source is [OpenSSL 4.1.1](https://github.com/openssl/openssl/releases/tag/openssl-4.1.1).
`Tools/BuildWebRTCOpenSSL.sh` downloads the upstream release archive, checks
SHA-256 against the value in the script, then builds static libraries and
headers under ignored `.build/webrtc-openssl/`. Run the script once before a
local WebRTC build or release build. Use its printed prefix for the build.
Distribute the upstream Apache 2.0 license notice with release bundles.

To update, check the [upstream download table](https://openssl-library.org/source/)
for the latest supported stable release. Change the version and SHA-256 in
`Tools/BuildWebRTCOpenSSL.sh`, the library path in `Package.swift`, and the
license path in `Tools/Bundle.swift` together. Download from the upstream release
page, independently verify its published SHA-256, build the new prefix, and
compile the C adapter against its headers. Review the OpenSSL migration notes
and any changed or deprecated calls in `Sources/CWebRTCDTLS/`. Run the focused
DTLS and WebRTC tests, then verify a signed app contains no runtime dependency
on `libssl.dylib` or `libcrypto.dylib` with `otool -L`.
