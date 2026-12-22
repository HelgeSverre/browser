# Working on Linux

The app needs macOS, but `Platform`, `DOM`, `HTML` and `CSS` also build on Linux, for example in a cloud container.

```sh
.agents/setup       # installs the Swift version in .swift-version, about a minute
agent/linux/test    # CSSTests, HTMLTests and SourceIndependenceTests
```

`test` builds a separate package in ignored `agent/output/linux`. It links the repository's sources and replaces `Darwin`, `CoreGraphics` and `simd` with the small versions in `shims/`. Extend a shim when a source file uses more of those modules. `agent/test` and `swift build` do not work on Linux.

## Limits

- `TextGranularityTests` is left out. Foundation on Linux cannot enumerate words.
- Layout, Graphics, Rendering, Web, WebRTC, Automation, Browser and Interface need a Mac, and so do Layout Atlas, Acid and the WPT worker. Report those suites as not run.
- `JavaScript` and `WebAssembly` import no graphics framework but have not been tried here.
- The GitHub access of a cloud session may not reach the project board. Name the pending board change in the issue.

Issues about CSS or HTML whose acceptance checks need no rendered page suit a Linux session best.
