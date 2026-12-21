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

## macOS architectures and bundle verification

The build script selects `darwin64-arm64-cc` on Apple Silicon and
`darwin64-x86_64-cc` on Intel Macs. `Package.swift` selects the matching
native archive at build time. A Browser bundle is therefore native to the Mac
that built it; the release process does not create a universal executable or
combine OpenSSL archives with `lipo`. Build and package separately on each
architecture if both are needed.

After `swift build -c release --product Browser` and
`swift Tools/Bundle.swift release`, verify the unsigned bundle before signing:

```sh
app=dist/Browser.app
binary="$app/Contents/MacOS/Browser"
lipo -archs "$binary"
otool -L "$binary" | rg 'lib(ssl|crypto)' && exit 1 || true
nm -gU "$binary" | rg '(_DTLS_method|_SSL_do_handshake)'
cmp .build/webrtc-openssl/openssl-4.1.1/LICENSE.txt \
  "$app/Contents/Resources/OpenSSL-LICENSE.txt"
```

The DTLS symbols must be present in the executable, `otool -L` must not list
`libssl.dylib` or `libcrypto.dylib`, and the bundled license must match the
downloaded source. The production signing and notarization step remains
`just package` or `just release`.

To update, check the [upstream download table](https://openssl-library.org/source/)
for the latest supported stable release. Change the version and SHA-256 in
`Tools/BuildWebRTCOpenSSL.sh`, the library path in `Package.swift`, and the
license path in `Tools/Bundle.swift` together. Download from the upstream release
page, independently verify its published SHA-256, build the new prefix, and
compile the C adapter against its headers. Review the OpenSSL migration notes
and any changed or deprecated calls in `Sources/CWebRTCDTLS/`. Run the focused
DTLS and WebRTC tests, then verify a signed app contains no runtime dependency
on `libssl.dylib` or `libcrypto.dylib` with `otool -L`.
