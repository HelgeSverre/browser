# Web MIDI device contract

[Web MIDI](https://github.com/HelgeSverre/browser/issues/3082) separates the
[device interface](../../Sources/Web/MIDIDevices.swift) from the Web bindings and
the macOS transport. The [working draft](https://www.w3.org/TR/2026/WD-webmidi-20261222/)
and [editor’s draft](https://webaudio.github.io/web-midi-api/) describe the
script-visible behavior.

## Discovery and lifetime

After policy and permission checks, create one `MIDIDeviceClient` per access
request. The provider starts discovery in `connect`. The first reply is either
a complete endpoint list (possibly empty) or a terminal startup error. Send a
new snapshot for each change, including a removal followed by an immediate
reconnect. Use the same opaque ID for the same port when possible. Inputs and
outputs need distinct IDs even when they share hardware. Keep unknown metadata
nil. Only software synthesizers require the software option.

The adapter serializes replies and input for each session. Report one result
for each open or close in command order. On removal drop open handles and
unsent output. The binding owns any pending reopen. The native callback should
hand bytes off its real-time thread before invoking the receiver. The receiver
queues values in the document inbox. Only the owning executor drains it and
touches script. Close the client on revocation or teardown to discard queued
events, detach the inbox and disconnect the session.

## Time and I/O

Use absolute `ContinuousClock.Instant` values throughout the provider. Convert
CoreMIDI host ticks against a paired sample of host time and the continuous
clock. Resample after wake. Capture the input receipt time separately from the
time a task becomes ready. Convert receipt time through the receiving realm’s
`PerformanceClock.timestamp(at:)`. Input chunks can contain partial or multiple
messages. The binding handles framing and SysEx permission for each access.

For an input split across deliveries, use the receipt time of the chunk that
completes the message. Dispatch real-time messages immediately with their own
receipt times, preserving any partial message. This follows the
[input algorithm](https://www.w3.org/TR/2026/WD-webmidi-20261222/#midiinput-interface)
and matches how [Chromium drains its input queue](https://github.com/chromium/chromium/blob/main/content/browser/media/midi_host.cc#L250-L313).
Expand running status on input so each event contains a complete message.
Only channel messages establish running status. A system common status or
SysEx cancels it, even if the access cannot receive SysEx.

Convert a send timestamp relative to the sender’s time origin once. Submit
validated, owned bytes to an open output. Send past deadlines immediately and
keep equal deadlines in submission order. Retain future work by session and
port until due. A destination-wide flush could cancel another client’s sends.
Clearing an output affects only that queue. Closing a connected port finishes
due data and discards future work. Disconnecting a session cancels all its
outstanding work.

## Hardware-free checks

Run `agent/test MIDIDeviceTests SourceIndependenceTests`. The
[test provider](../../Tests/WebTests/TestMIDIDevices.swift) starts at a
continuous clock sample. Only `advance(by:)` moves its clock. Use the same
initial instant for a test realm and derive deadlines from that instant.

## Window port lifecycle

[The editor’s draft](https://webaudio.github.io/web-midi-api/#midiport-interface)
leaves three cases open to interpretation. The binding follows these rules.

- [Disconnected close](https://github.com/WebAudio/web-midi-api/pull/296)
  follows the numbered algorithm. Clear queued output, cancel the intent to
  reopen, move to closed and resolve with the same port. Closing an already
  closed port resolves without an event.
- [Reconnect](https://github.com/WebAudio/web-midi-api/pull/298) retries an
  open when a pending port returns. Reuse the wrapper while script holds it.
  Report connected and open after success or connected and closed after
  failure. An explicit open while still unplugged resolves as pending.
- [State notification](https://github.com/WebAudio/web-midi-api/pull/302)
  describes one transition even when both state and connection change. Send
  a separate event to the port and then its access object. Both events carry
  that port. Initial discovery fills the maps silently.

[Chromium’s MIDIPort](https://github.com/chromium/chromium/blob/main/third_party/blink/renderer/modules/webmidi/midi_port.cc)
also resolves close, retries on reconnection and dispatches once at each
target in this order. The injected session additionally reports open failure,
so a busy device can exercise the failed retry without hardware.
