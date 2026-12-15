# Network response collection

The old response path resumed `URLSession.AsyncBytes` once per byte. A 20 MiB
body meant more than twenty million loop iterations. The new collector appends
each incoming `Data` chunk directly and checks the remaining allowance before
the append. It also rejects an excessive advertised length before accepting
the response. Both checks use the same 20 MiB bound.

Each data task retains [its own delegate](https://developer.apple.com/documentation/foundation/urlsessiontask/delegate).
The delegate uses a Swift `Mutex` for its buffer and completion state. Registering
the continuation and checking cancellation under the same lock prevents a
cancelled suspended request from losing its completion. All network calls and
continuation resumes happen outside the lock. Redirects still go through
`BrowserSession` for per-hop policy and cookie checks.

## Release benchmark

A Swift Network.framework listener bound to 127.0.0.1 sent 12 consecutive
1 MiB HTTP responses per sample, each with a content length and a new
connection. A single ephemeral session requested the bodies, checking every
byte against the original payload. Five samples per implementation used the
same Swift 6.2.4 release build settings and base revision 0c0033d. The
candidate replaced only the networking implementation. Build time is excluded.

| Collector | Time for 12 MiB in milliseconds | Median |
| --- | --- | ---: |
| AsyncBytes per byte | 1734, 1894, 1651, 1597, 1649 | 1651 ms |
| Data chunks | 41.4, 32.8, 34.7, 46.9, 33.0 | 34.7 ms |

Median local throughput improved by about 47.5×. This isolates response
collection. Internet page loads also depend on DNS, TLS, server latency,
document processing and rendering.

The same loopback listener served a 302 response that set a cookie. The final
URL and cookie were both verified on the second request. The synthetic
networking suite also covers cancellation before and during transport,
declared and undeclared oversized bodies, mixed content, cross-site requests
and policy rejection. Benchmarks stay out of CI.
