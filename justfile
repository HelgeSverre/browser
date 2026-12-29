set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

# Every Swift command here uses the toolchain that the agents build with.
export TOOLCHAINS := `head -n 1 agent/toolchain`

[private]
default:
    @just --list --unsorted

[private]
@prepare-webrtc:
    Tools/BuildWebRTCOpenSSL.sh

# Build the development app bundle.
[group('build')]
@build: prepare-webrtc
    agent/build -v --product Browser
    swift Tools/Bundle.swift debug

# Remove the SwiftPM build directory and the development app bundle.
[group('build')]
@clean:
    swift package reset
    rm -rf dist

# Launch a development window, optionally with a URL.
[group('run')]
@dev *args: build
    open -n "$PWD/dist/Browser.app" --args "$@"

# Launch an optimized build, optionally with a URL.
[group('run')]
@run *args: bundle-release
    open -n "$PWD/dist/Browser.app" --args "$@"

# Save a full-page screenshot of a URL or file, with optional Snapshot options.
[group('run')]
@screenshot url *args: prepare-webrtc
    mkdir -p agent/output
    swift run -c release Snapshot "$1" agent/output/screenshot.png 1280 800 --full-page --scripts "${@:2}"
    open "$PWD/agent/output/screenshot.png"

# Open the interface gallery on a board: tokens, buttons, tabs, controls, menus, settings, start, bookmarks, console, network or permissions.
[group('run')]
@gallery board="tokens":
    swift run Gallery --board "$1"

# Run the test suite.
[group('test')]
@test *args: prepare-webrtc
    swift test "$@"

# Compare Acid1, Acid2 and Acid3 with their references in Preview.
[group('test')]
@acid: prepare-webrtc
    BROWSER_WRITE_ACID=1 swift test --filter AcidTests
    open -a Preview "$PWD/agent/output/acid/report.png"

# Install an optimized build in ~/Applications.
[group('install')]
@install: prepare-webrtc
    agent/build -v -c release --product Browser
    swift Tools/Bundle.swift release install

# Rebuild and replace the installed app.
[group('install')]
reinstall: install

# Remove the installed app.
[group('install')]
@uninstall:
    swift Tools/Bundle.swift uninstall

# Check the Developer ID identity and notary profile.
[group('release')]
@release-status:
    security find-identity -v -p codesigning | grep 'Developer ID Application' || echo 'no Developer ID Application identity'
    xcrun notarytool history --output-format json --keychain-profile "${APPLE_NOTARY_PROFILE:-$(plutil -extract notaryProfile raw -o - ~/.config/terminal/release.json)}" | head -c 200; echo

# Build and sign with Developer ID, without notarization (dist/release).
[group('release')]
@package: bundle-release
    Tools/release.sh --no-notarize

# Build, sign, notarize and staple (dist/release).
[group('release')]
@release: bundle-release
    Tools/release.sh

[private]
@bundle-release: prepare-webrtc
    agent/build -v -c release --product Browser
    swift Tools/Bundle.swift release
