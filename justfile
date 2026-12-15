set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

[private]
default:
    @just --list --unsorted

# Build the development app bundle.
@build:
    swift build --product Browser
    swift Tools/Bundle.swift debug

# Launch a development window, optionally with a URL.
@dev *args: build
    open -n "$PWD/dist/Browser.app" --args "$@"

# Run the test suite.
@test *args:
    swift test "$@"

# Install an optimized build in ~/Applications.
@install:
    swift build -c release --product Browser
    swift Tools/Bundle.swift release install

# Rebuild and replace the installed app.
reinstall: install

# Remove the installed app.
@uninstall:
    swift Tools/Bundle.swift uninstall
