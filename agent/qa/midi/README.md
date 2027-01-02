# Web MIDI checks

Run from the repository root. The standard behavioral tests use injected devices.
The other checks below are opt-in.

```sh
agent/test MIDIDeviceTests MIDIAccessTests MIDIUniversalPacketTests SourceIndependenceTests
agent/qa/wpt/midi /path/to/wpt
agent/with-benchmark-lock env BROWSER_TEST_COREMIDI=1 agent/test CoreMIDITests
agent/build --product Browser
agent/qa/midi/check
```

The [offline WPT runner](../wpt/midi) reads Git objects from the revision pinned in
[the upstream runner](../wpt/README.md). It leaves the checkout alone. The
generated HTML wrapper loads the upstream testharness, parser, IDL harness,
testdriver and Window script. The vendor hook accepts only a SysEx grant. The
runner uses an isolated HTTPS origin with no network or physical MIDI provider.
The native transport test creates two temporary CoreMIDI endpoints and addresses
only their unique names. It also exercises teardown with input in flight.

## Live shell

Use an idle logged-in Mac with terminal Accessibility permission, Node.js and
the local Swift Virtual Piano app. Run `./build-app` in `~/code/virtual-piano`
to build it. The check runs the app's headless probe and two temporary
browser profiles under the benchmark lock. The browser windows can take focus.
Every accessibility action targets the child PID. A loopback server runs
the [neutral test page](page.html) and receives its observations.

The first profile dismisses and then denies access. The second grants ordinary
and SysEx access separately, verifies input and timed output, clears and closes
one of two outputs, removes and recreates ports, resets both permissions, then
navigates with an unanswered prompt and a scheduled send. Only the uniquely
named test destination receives messages. The log reports host times, input
event times, output offsets and state transitions. Timing tolerances detect
misordering or gross clock errors on a shared Mac. They are not latency targets.

To substitute another local test probe set `MIDI_PROBE` to its executable.
The driver invokes it with `--probe <UUID>`. It creates a source named
`<UUID> Keys` and destination named `<UUID> Monitor` with manufacturer
`Virtual Piano`. Commands are newline-delimited `send <hex UMP words>`,
`remove`, `connect` (restore the same unique IDs) and `quit`. JSON lines
carry an event (`ready`, `sent`, `receive`, `removed`, `connected`, `closed`
or `error`), host time `ns` in nanoseconds and an array `words` of lowercase
eight-digit hex words. The probe disposes its endpoints on quit and EOF.
