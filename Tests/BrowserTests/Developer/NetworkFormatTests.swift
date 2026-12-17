import Foundation
import Interface
import Networking
import Testing

@testable import Browser

@Suite("Network formatting")
struct NetworkFormatTests {
    private func request(
        _ address: String = "https://example.org/data",
        _ adjust: (inout NetworkRequest) -> Void = { _ in }
    ) -> NetworkRequest {
        var request = NetworkRequest(id: 1, address: address, state: .finished, status: 200, statusText: "OK")
        adjust(&request)
        return request
    }

    @Test(
        arguments: [
            (0, "0 B"), (58, "58 B"), (999, "999 B"), (1000, "1.0 kB"), (4100, "4.1 kB"), (61_000, "61.0 kB"),
            (99_940, "99.9 kB"), (99_950, "100 kB"), (164_000, "164 kB"), (999_499, "999 kB"),
            (999_500, "1.0 MB"), (1_250_000, "1.3 MB"), (99_960_000, "100 MB"), (2_500_000_000, "2500 MB"),
            (-5, "0 B"),
        ]
    )
    func bytesAreWholeUnderAThousandThenKilobytesAndMegabytes(count: Int, text: String) {
        #expect(NetworkFormat.bytes(count) == text)
    }

    @Test(
        arguments: [
            (Duration.zero, "0 ms"), (.microseconds(400), "0 ms"), (.microseconds(600), "1 ms"),
            (.milliseconds(31), "31 ms"), (.milliseconds(842), "842 ms"), (.microseconds(999_400), "999 ms"),
            (.microseconds(999_600), "1.00 s"), (.milliseconds(1234), "1.23 s"), (.seconds(75), "75.00 s"),
            (.milliseconds(-5), "0 ms"),
        ]
    )
    func timesAreMillisecondsUnderASecondThenSecondsWithTwoDecimals(duration: Duration, text: String) {
        #expect(NetworkFormat.duration(duration) == text)
    }

    @Test(
        arguments: [
            ("https://example.org/cart", "cart"), ("https://example.org/css/cart.css", "cart.css"),
            ("https://api.example.org/prices?currency=EUR", "prices?currency=EUR"),
            ("https://example.org/", "example.org"), ("https://example.org", "example.org"),
            ("https://example.org/?page=2", "?page=2"), ("https://example.org/docs/", "docs/"),
            ("https://example.org/a%20b.png#top", "a%20b.png"),
            ("data:image/png;base64,AAAA", "data:image/png"), ("data:text/plain,hello", "data:text/plain"),
            ("about:blank", "about:blank"), ("not an address", "not an address"), ("", ""),
        ]
    )
    func aRequestIsCalledByTheEndOfItsPathWithItsQuery(address: String, name: String) {
        #expect(NetworkFormat.name(of: address) == name)
    }

    @Test(
        arguments: [
            ("https://example.org/cart", "example.org", nil),
            ("https://EXAMPLE.org/cart", "example.org", nil),
            ("https://api.example.org/cart", "example.org", "api"),
            ("https://a.b.example.org/cart", "example.org", "a.b"),
            ("https://fonts.example.net/text.woff2", "example.org", "fonts.example.net"),
            ("https://notexample.org/x", "example.org", "notexample.org"),
            ("http://localhost:8080/x", "localhost:3000", "localhost:8080"),
            ("http://localhost:8080/x", "localhost:8080", nil), ("https://example.org/x", nil, "example.org"),
            ("data:text/plain,hello", "example.org", nil), ("not an address", "example.org", nil),
        ] as [(String, String?, String?)]
    )
    func theHostFollowsTheNameOnlyWhenItIsNotTheDocuments(address: String, document: String?, suffix: String?)
    {
        #expect(NetworkFormat.hostSuffix(of: address, document: document) == suffix)
    }

    @Test func aLongNameIsCutBeforeItIsLaidOut() {
        let long = "https://example.org/" + String(repeating: "a", count: 5000)
        #expect(NetworkFormat.name(of: long).count == 301)
        #expect(NetworkFormat.name(of: long).hasSuffix("…"))
        #expect(NetworkFormat.shown(String(repeating: "b", count: 9000)).count == 8193)
        #expect(NetworkFormat.shown("short") == "short")
    }

    @Test func statusSizeTimeAndInitiatorFollowTheStateOfTheRequest() {
        func cells(_ request: NetworkRequest) -> [String] {
            [
                NetworkFormat.status(of: request), NetworkFormat.size(of: request),
                NetworkFormat.time(of: request),
                NetworkFormat.statusLine(of: request),
            ]
        }
        let finished = request {
            $0.transferredSize = 4100
            $0.duration = .milliseconds(96)
        }
        #expect(cells(finished) == ["200", "4.1 kB", "96 ms", "200 OK"])
        // A reply from the cache went over no network.
        #expect(cells(request { $0.fromCache = true }) == ["200", "cache", "", "200 OK"])
        let missing = request {
            $0.state = .failed("HTTP error")
            $0.status = 404
            $0.statusText = "Not Found"
            $0.transferredSize = 58
            $0.duration = .milliseconds(31)
        }
        #expect(cells(missing) == ["404", "58 B", "31 ms", "404 Not Found"])
        let unreachable = request {
            $0.state = .failed("Network error")
            $0.status = nil
            $0.duration = .milliseconds(12)
        }
        #expect(cells(unreachable) == ["Failed", "", "12 ms", "Failed: Network error"])
        let blocked = request {
            $0.state = .blocked("CORS")
            $0.status = nil
            $0.duration = .milliseconds(6)
        }
        #expect(cells(blocked) == ["Blocked", "", "", "Blocked: CORS"])
        let pending = request {
            $0.state = .pending
            $0.status = nil
        }
        #expect(cells(pending) == ["Pending", "", "", "Pending"])
        // The source of a request is named as a request is, with its line; the engine's words stay.
        #expect(NetworkFormat.initiator(of: request { $0.initiator = "Address field" }) == "Address field")
        #expect(
            NetworkFormat.initiator(of: request { $0.initiator = "https://example.org/js/cart.js" })
                == "cart.js"
        )
        let line = request {
            $0.initiator = "https://example.org/js/cart.js"
            $0.line = 31
        }
        #expect(NetworkFormat.initiator(of: line) == "cart.js:31")
        #expect(
            NetworkRequest.Kind.allCases.map(NetworkFormat.title) == [
                "Document", "Style sheet", "Script", "Image", "Font", "Fetch", "Other",
            ]
        )
    }

    @Test func kindsAndAddressTextFilterTheList() {
        typealias Filter = NetworkList.KindFilter
        let requests = NetworkRequest.Kind.allCases.enumerated().map { index, kind in
            NetworkRequest(id: UInt64(index), address: "https://example.org/\(kind.rawValue)", kind: kind)
        }
        func ids(_ kind: Filter, _ text: String = "") -> [UInt64] {
            NetworkList.matching(requests, kind: kind, text: text).shown.map(\.id)
        }
        #expect(
            Filter.allCases.map(\.title) == ["All", "Document", "Style", "Script", "Image", "Font", "Fetch"]
        )
        // A request of no known kind shows under All alone.
        #expect(ids(.all) == [0, 1, 2, 3, 4, 5, 6])
        #expect(Filter.allCases.dropFirst().map { ids($0) } == [[0], [1], [2], [3], [4], [5]])
        #expect(ids(.all, "  STYLE ") == [1])
        #expect(ids(.all, "example.org/f") == [4, 5])
        #expect(ids(.font, "example.org/f") == [4])
        #expect(ids(.image, "script").isEmpty)
    }

    @Test func totalsCountWhatIsShownAndLeaveOutWhatIsZero() {
        let requests = [
            request { $0.transferredSize = 4100 },
            request {
                $0.transferredSize = 900
                $0.fromCache = true
            },
            request {
                $0.state = .failed("HTTP error")
                $0.transferredSize = 58
            },
            request { $0.state = .blocked("CORS") },
        ]
        typealias Part = NetworkList.Totals.Part
        let all = NetworkList.totals(of: requests, all: 4, load: .milliseconds(842))
        #expect(
            all.parts == [
                Part(text: "4 requests"), Part(text: "4.2 kB transferred"), Part(text: "Loaded in 842 ms"),
                Part(text: "1 failed", tone: .error), Part(text: "1 blocked", tone: .warning),
            ]
        )
        #expect(all.text == "4 requests, 4.2 kB transferred, Loaded in 842 ms, 1 failed, 1 blocked")
        // Under a filter the count says how many of all, and a page still loading has no load time.
        let some = NetworkList.totals(of: Array(requests.prefix(1)), all: 4, load: nil)
        #expect(some.parts == [Part(text: "1 of 4 requests"), Part(text: "4.1 kB transferred")])
        #expect(
            NetworkList.totals(of: [requests[0]], all: 1, load: nil).parts.first == Part(text: "1 request")
        )
        #expect(NetworkList.totals(of: [], all: 0, load: nil).text == "0 requests, 0 B transferred")
    }

    @Test func theTimelineIsAsLongAsTheLastRequestAndSplitsEachIntoWaitAndDownload() {
        let first = request {
            $0.start = .zero
            $0.duration = .milliseconds(100)
            $0.timing.download = .milliseconds(20)
        }
        let last = request {
            $0.start = .milliseconds(300)
            $0.duration = .milliseconds(100)
        }
        let blocked = request {
            $0.start = .milliseconds(200)
            $0.state = .blocked("CORS")
            $0.duration = .milliseconds(6)
        }
        let pending = request {
            $0.start = .milliseconds(350)
            $0.state = .pending
        }
        let span = NetworkList.span(of: [first, last, blocked, pending])
        #expect(span == .milliseconds(400))
        #expect(NetworkList.timeline(of: first, span: span) == TimelineSpan(start: 0, wait: 0.2, load: 0.05))
        // A request whose download was not measured is all wait.
        #expect(NetworkList.timeline(of: last, span: span) == TimelineSpan(start: 0.75, wait: 0.25, load: 0))
        // A blocked or a pending request has a place and no length.
        #expect(NetworkList.timeline(of: blocked, span: span) == TimelineSpan(start: 0.5, wait: 0, load: 0))
        #expect(NetworkList.timeline(of: pending, span: span) == TimelineSpan(start: 0.875, wait: 0, load: 0))
        #expect(NetworkList.span(of: []) == .zero)
        #expect(NetworkList.timeline(of: first, span: .zero) == TimelineSpan(start: 0, wait: 0, load: 0))
    }

    @Test func aRowHasACellForEachColumnAndReadsNameStatusKindSizeAndTime() {
        let failed = request("https://api.example.org/prices?currency=EUR") {
            $0.kind = .fetch
            $0.state = .failed("HTTP error")
            $0.status = 404
            $0.transferredSize = 58
            $0.duration = .milliseconds(31)
            $0.initiator = "https://example.org/cart.js"
            $0.line = 31
        }
        let row = NetworkList.row(for: failed, documentHost: "example.org", span: .milliseconds(62))
        #expect(row.identifier == "network-row.1" && row.mark == .error)
        #expect(
            row.cells == [
                TableCell("prices?currency=EUR", suffix: " · api", tone: .primary),
                TableCell("404", tone: .status, isCode: true), TableCell("Fetch"), TableCell("cart.js:31"),
                TableCell("58 B"), TableCell("31 ms"), .timeline(TimelineSpan(start: 0, wait: 0.5, load: 0)),
            ]
        )
        #expect(row.label == "prices?currency=EUR · api, 404, Fetch, 58 B, 31 ms")
        #expect(row.cells.count == NetworkList.columns.count)
        // Beside the pane the row keeps its name alone, and still reads in full.
        let narrow = NetworkList.row(for: failed, documentHost: "example.org", span: .zero, nameOnly: true)
        #expect(narrow.cells == [row.cells[0]] && narrow.label == row.label)
        let blocked = NetworkList.row(
            for: request { $0.state = .blocked("CORS") },
            documentHost: "example.org",
            span: .zero
        )
        #expect(blocked.mark == .warning && blocked.label == "data, Blocked, Other")
        #expect(NetworkList.row(for: request(), documentHost: nil, span: .zero).mark == .none)
        // The first document request of each navigation names its host.
        let hosts = NetworkList.documentHosts(of: [
            request("https://example.org/a") { $0.kind = .document },
            request("https://frames.example.net/b") { $0.kind = .document },
            request("https://example.net/c") {
                $0.kind = .document
                $0.navigationID = 1
            },
        ])
        #expect(hosts == [0: "example.org", 1: "example.net"])
    }

    @Test func headersAreListedByNameWithOneLineForEachValue() {
        let failed = request("https://example.org/api/prices?currency=EUR") {
            $0.state = .failed("HTTP error")
            $0.status = 404
            $0.statusText = "Not Found"
            $0.serverAddress = "203.0.113.10"
            $0.initiator = "https://example.org/cart.js"
            $0.line = 31
            $0.responseHeaders = ["set-cookie": ["a=1", "b=2"], "Content-Type": ["application/json"]]
            $0.requestHeaders = ["accept": ["*/*"]]
        }
        #expect(
            NetworkDetail.headerGroups(for: failed) == [
                KeyValueGroup(
                    "Request",
                    [
                        KeyValueItem("Address", "https://example.org/api/prices?currency=EUR"),
                        KeyValueItem("Method", "GET"), KeyValueItem("Status", "404 Not Found", tone: .error),
                        KeyValueItem("Server address", "203.0.113.10"),
                        KeyValueItem("Started by", "cart.js:31"),
                    ]
                ),
                KeyValueGroup(
                    "Response headers",
                    [
                        KeyValueItem("Content-Type", "application/json"), KeyValueItem("set-cookie", "a=1"),
                        KeyValueItem("set-cookie", "b=2"),
                    ]
                ),
                KeyValueGroup("Request headers", [KeyValueItem("accept", "*/*")]),
            ]
        )
        // What is not known is left out; a blocked request says why in the warning colour.
        let blocked = request {
            $0.state = .blocked("Mixed content")
            $0.status = nil
            $0.initiator = "Address field"
        }
        #expect(
            NetworkDetail.headerGroups(for: blocked) == [
                KeyValueGroup(
                    "Request",
                    [
                        KeyValueItem("Address", "https://example.org/data"), KeyValueItem("Method", "GET"),
                        KeyValueItem("Status", "Blocked: Mixed content", tone: .warning),
                        KeyValueItem("Started by", "Address field"),
                    ]
                )
            ]
        )
    }

    @Test func partsOfARequestFollowEachOtherAndAReusedConnectionMarksWhatItSaved() {
        let reused = request {
            $0.start = .milliseconds(412)
            $0.duration = .milliseconds(31)
            $0.timing = NetworkRequest.Timing(
                queued: .milliseconds(1),
                requestSent: .milliseconds(1),
                waiting: .milliseconds(27),
                download: .milliseconds(2),
                reusedConnection: true
            )
        }
        let whole = 31.0
        #expect(
            NetworkDetail.phases(for: reused) == [
                Phase("Queued", start: 0, length: 1 / whole, trailing: "1 ms"),
                Phase("Name lookup", start: 1 / whole, length: 0, trailing: "reused", isSkipped: true),
                Phase("Connect", start: 1 / whole, length: 0, trailing: "reused", isSkipped: true),
                Phase("Secure handshake", start: 1 / whole, length: 0, trailing: "reused", isSkipped: true),
                Phase("Request sent", start: 1 / whole, length: 1 / whole, trailing: "1 ms"),
                Phase(
                    "Waiting for the server",
                    start: 2 / whole,
                    length: 27 / whole,
                    tone: .light,
                    trailing: "27 ms"
                ),
                Phase("Download", start: 29 / whole, length: 2 / whole, tone: .solid, trailing: "2 ms"),
            ]
        )
        #expect(NetworkDetail.timingStart(of: reused) == "Started 412 ms after the page began loading")
        #expect(NetworkDetail.timingTotal(of: reused) == "31 ms in all")
        #expect(NetworkDetail.timingNote(for: reused) == NetworkDetail.reusedNote + NetworkDetail.barsNote)
        // A new connection shows what it measured and leaves out what it did not, such as a
        // handshake over plain HTTP.
        let fresh = request {
            $0.timing = NetworkRequest.Timing(
                nameLookup: .milliseconds(10),
                connect: .milliseconds(30),
                waiting: .milliseconds(60),
                reusedConnection: false
            )
        }
        #expect(
            NetworkDetail.phases(for: fresh).map(\.label) == [
                "Name lookup", "Connect", "Waiting for the server",
            ]
        )
        #expect(NetworkDetail.phases(for: fresh).map(\.start) == [0, 0.1, 0.4])
        #expect(NetworkDetail.timingNote(for: fresh) == NetworkDetail.barsNote)
        // Nothing measured: no bars, and the sentence says so.
        let bare = request { $0.state = .pending }
        #expect(NetworkDetail.phases(for: bare).isEmpty)
        #expect(NetworkDetail.timingTotal(of: bare) == "Not finished")
        #expect(NetworkDetail.timingNote(for: bare) == NetworkDetail.noPhasesNote + NetworkDetail.barsNote)
        // Parts of no length do not divide by nothing.
        let instant = request { $0.timing = NetworkRequest.Timing(queued: .zero, download: .zero) }
        #expect(NetworkDetail.phases(for: instant).map(\.start) == [0, 0])
    }

    @Test func recordedTextUsesTheSelectedResponseCharset() throws {
        let log = NetworkLog()
        let feed = NetworkFeed(log)
        feed.recording.set(true)
        let source = NetworkLog.Source(log.navigate(), kind: .fetch)
        let url = try #require(URL(string: "https://example.test/text"))
        let bytes = Data([0x63, 0x61, 0x66, 0xE9, 0x20, 0x80])
        source.begin(url, method: "POST").finish(
            Response(
                data: bytes,
                url: url,
                status: 200,
                mimeType: nil,
                headers: ["Content-Type": [#"text/plain; charset="ISO-8859-1""#]]
            )
        )
        let request = try #require(feed.snapshot().first)
        let headers = NetworkDetail.headerGroups(for: request)
        #expect(headers.first?.items.contains(KeyValueItem("Method", "POST")) == true)
        let body = try #require(feed.body(request.id))
        #expect(body.data == bytes)
        let response = NetworkDetail.response(for: request, body: body)
        #expect(response.raw == [CodeLine("café €")])
        #expect(response.size == "6 bytes")
    }

    @Test(
        arguments: [
            (Data("ø".utf8), nil, "ø"),
            (Data("ø".utf8), "unknown", "ø"),
            (Data([0x80, 0x81, 0xE9]), "latin1", "€\u{81}é"),
            (Data([0xEF, 0xBB, 0xBF, 0xC3, 0xA9]), "windows-1252", "é"),
            (Data([0xFE, 0xFF, 0x00, 0xE9]), "utf-16le", "é"),
            (Data([0xFF, 0xFE, 0xE9, 0x00, 0x41]), "utf-8", "é\u{FFFD}"),
            (Data([0x00, 0xE9]), "utf-16be", "é"),
            (Data([0x3D, 0xD8, 0x00]), "utf-16", "\u{FFFD}"),
        ] as [(Data, String?, String)]
    )
    func textUsesTheByteOrderMarkThenTheCharsetThenUTF8(data: Data, charset: String?, expected: String) {
        let body = NetworkRequest.Body(data: data, mediaType: "text/plain", charset: charset)
        #expect(NetworkDetail.response(for: request(), body: body).raw == [CodeLine(expected)])
    }

    @Test func responseLimitsBytesBeforeDecoding() {
        let cap = NetworkDetail.largestBody
        let data = Data(repeating: 0xE9, count: cap + 1)
        let body = NetworkRequest.Body(data: data, mediaType: "text/plain", charset: "windows-1252")
        let response = NetworkDetail.response(for: request(), body: body)
        #expect(response.truncated)
        #expect(response.raw?.first?.text.count == cap)
    }

    @Test func aBodyIsShownAsTextSetOutAsJSONOrDescribedInWords() {
        typealias Body = NetworkRequest.Body
        func text(_ lines: [CodeLine]?) -> String? { lines?.map(\.text).joined(separator: "\n") }
        let json = Data(#"{"error":"not_found","count":2}"#.utf8)
        let found = NetworkDetail.response(
            for: request { $0.mediaType = "application/json" },
            body: Body(data: json, mediaType: "application/json; charset=utf-8")
        )
        #expect(
            found.type == "application/json; charset=utf-8" && found.size == "31 bytes" && !found.truncated
        )
        #expect(text(found.raw) == #"{"error":"not_found","count":2}"#)
        #expect(text(found.formatted) == "{\n  \"error\": \"not_found\",\n  \"count\": 2\n}")
        #expect(found.note == nil)
        let encoded = NetworkDetail.response(
            for: request(),
            body: Body(
                data: Data([0x5B, 0x22, 0xE9, 0x22, 0x5D]),
                mediaType: "application/json",
                charset: "latin1"
            )
        )
        #expect(text(encoded.raw) == #"["é"]"#)
        #expect(text(encoded.formatted) == "[\n  \"é\"\n]")
        // JSON by its type that does not read as JSON, and text of another type, are shown as they came.
        let broken = NetworkDetail.response(
            for: request(),
            body: Body(data: Data("{oops".utf8), mediaType: "text/json")
        )
        #expect(text(broken.raw) == "{oops" && broken.formatted == nil)
        let sheet = NetworkDetail.response(
            for: request(),
            body: Body(data: Data("a { }\r\nb { }\n".utf8), mediaType: "text/css", truncated: true)
        )
        #expect(
            sheet.raw == [CodeLine("a { }"), CodeLine("b { }")] && sheet.formatted == nil && sheet.truncated
        )
        // JSON under a type that is not JSON is never set out.
        let plain = NetworkDetail.response(for: request(), body: Body(data: json, mediaType: "text/plain"))
        #expect(plain.formatted == nil && plain.raw?.count == 1)
        // A body of no stated type is text when it reads as text.
        #expect(
            NetworkDetail.response(for: request(), body: Body(data: Data("hello".utf8))).raw == [
                CodeLine("hello")
            ]
        )
        let image = request {
            $0.kind = .image
            $0.decodedSize = 61_000
        }
        let binary = NetworkDetail.response(
            for: image,
            body: Body(data: Data([0x89, 0x50, 0, 1]), mediaType: "image/png", charset: "latin1")
        )
        #expect(binary.raw == nil && binary.note == "Image, 61.0 kB. Binary data is not shown.")
        #expect(binary.size == "4 bytes")
        #expect(
            NetworkDetail.response(for: request(), body: Body(data: Data([0, 159, 146, 150]))).raw == nil
        )
        // Nothing kept, nothing yet, and nothing at all.
        #expect(
            NetworkDetail.response(for: image, body: nil).note
                == "Image, 61.0 kB. The response body was not kept."
        )
        #expect(
            NetworkDetail.response(for: request { $0.state = .pending }, body: nil).note
                == "The response has not arrived yet."
        )
        #expect(
            NetworkDetail.response(for: request { $0.state = .blocked("CORS") }, body: nil).note
                == "The request was blocked, so there is no response."
        )
        let unreachable = request {
            $0.state = .failed("Network error")
            $0.status = nil
        }
        #expect(
            NetworkDetail.response(for: unreachable, body: nil).note
                == "The request failed before a response arrived."
        )
        let empty = NetworkDetail.response(for: request(), body: Body(data: Data(), mediaType: "text/plain"))
        #expect(empty.note == "The response has no body." && empty.size == "0 bytes" && empty.raw == nil)
        #expect(
            NetworkDetail.response(for: request(), body: Body(data: Data([65]), mediaType: "text/plain")).size
                == "1 byte"
        )
        #expect(NetworkDetail.response(for: request(), body: nil).type == "Unknown type")
        // More lines than are shown end in a line that says how many were left out.
        let many = (1...2003).map { "line \($0)" }.joined(separator: "\n")
        let cut = NetworkDetail.lines(of: many)
        #expect(cut.count == 2001 && cut[1999].text == "line 2000")
        #expect(cut.last == CodeLine([LogRun("… 3 more lines not shown", .tertiary)]))
    }

    @Test(
        arguments: [
            ("application/json", true), ("Application/JSON; charset=utf-8", true), ("text/json", true),
            ("application/problem+json", true), ("text/plain", false), ("application/jsonp", false),
            ("image/png", false), ("", false), (nil, false),
        ] as [(String?, Bool)]
    )
    func jsonIsToldByTheMediaType(mediaType: String?, expected: Bool) {
        #expect(NetworkDetail.isJSON(mediaType) == expected)
    }
}

@Suite("Network JSON printer")
struct NetworkJSONTests {
    private func text(_ source: String) -> String? {
        NetworkJSON.lines(source)?.map(\.text).joined(separator: "\n")
    }

    @Test func membersGoOneToALineInTheColoursOfWhatTheyAre() {
        let lines = NetworkJSON.lines(#"{"error":"not_found","items":[1,true,null],"empty":{}}"#)
        #expect(
            lines == [
                CodeLine([LogRun("{", .tertiary)]),
                CodeLine([
                    LogRun("  \"error\"", .keyword), LogRun(": ", .tertiary),
                    LogRun("\"not_found\"", .string),
                    LogRun(",", .tertiary),
                ]),
                CodeLine([LogRun("  \"items\"", .keyword), LogRun(": ", .tertiary), LogRun("[", .tertiary)]),
                CodeLine([LogRun("    1", .number), LogRun(",", .tertiary)]),
                CodeLine([LogRun("    true", .keyword), LogRun(",", .tertiary)]),
                CodeLine([LogRun("    null", .keyword)]),
                CodeLine([LogRun("  ]", .tertiary), LogRun(",", .tertiary)]),
                CodeLine([
                    LogRun("  \"empty\"", .keyword), LogRun(": ", .tertiary), LogRun("{", .tertiary),
                    LogRun("}", .tertiary),
                ]),
                CodeLine([LogRun("}", .tertiary)]),
            ]
        )
    }

    @Test(
        arguments: [
            ("[]", "[]"), (" { } ", "{}"), ("12", "12"), ("-0.5e+10", "-0.5e+10"), ("\"text\"", "\"text\""),
            ("false", "false"), ("[ 1 ,\n\t2 ]", "[\n  1,\n  2\n]"),
            // A string is shown as it is written: nothing in it is decoded or run.
            (#"["a\"b\u00e9\n", "</script>"]"#, "[\n  \"a\\\"b\\u00e9\\n\",\n  \"</script>\"\n]"),
            (#"{"a":{"b":[]}}"#, "{\n  \"a\": {\n    \"b\": []\n  }\n}"),
        ]
    )
    func jsonIsSetOutWithoutChangingAnyPieceOfIt(source: String, expected: String) {
        #expect(text(source) == expected)
    }

    @Test(
        arguments: [
            "", "   ", "{", "[1,]", "[1 2]", "{a:1}", "{\"a\" 1}", "{\"a\":}", "\"unterminated", "01", "1.",
            "-",
            "1e", "tru", "nul", "{} x", "[\"\\x\"]", "[\"\\u12G4\"]", "[\"tab\there\"]", "'single'", "NaN",
            "[1] [2]", "undefined",
        ]
    )
    func whatIsNotJSONIsNotSetOut(source: String) {
        #expect(NetworkJSON.lines(source) == nil)
    }

    @Test func nestingTextLengthAndLinesAreBounded() {
        func nested(_ depth: Int) -> String {
            String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        }
        #expect(NetworkJSON.lines(nested(64)) != nil)
        #expect(NetworkJSON.lines(nested(65)) == nil)
        #expect(NetworkJSON.lines(nested(100_000)) == nil)
        // A scalar in the deepest list does not count as a level.
        #expect(
            NetworkJSON.lines(String(repeating: "[", count: 64) + "1" + String(repeating: "]", count: 64))
                != nil
        )
        // A text longer than a body can be is not read at all.
        let long = "\"" + String(repeating: "a", count: NetworkJSON.largest) + "\""
        #expect(NetworkJSON.lines(long) == nil)
        // More lines than are shown: the text is read to its end, and cut with a note.
        let many = "[" + (1...3000).map(String.init).joined(separator: ",") + "]"
        let cut = NetworkJSON.lines(many)
        #expect(cut?.count == 2001)
        #expect(cut?[1999].text == "  1999,")
        #expect(cut?.last == CodeLine([LogRun("… 1002 more lines not shown", .tertiary)]))
        // Cut or not, a text that turns out not to be JSON after the cut is not set out.
        #expect(NetworkJSON.lines(String(many.dropLast())) == nil)
    }
}

@Suite("Network bar layout")
struct NetworkBarLayoutTests {
    @Test func itemsFlowOntoNewLinesWhenTheyDoNotFit() {
        let wide = FlowLayout.frames(widths: [50, 60, 70], in: 220, itemHeight: 15, gap: 16, lineGap: 4)
        #expect(wide.frames.map(\.minX) == [0, 66, 142] && wide.frames.allSatisfy { $0.minY == 0 })
        #expect(wide.height == 15)
        let narrow = FlowLayout.frames(widths: [50, 60, 70], in: 130, itemHeight: 15, gap: 16, lineGap: 4)
        #expect(
            narrow.frames.map(\.origin) == [CGPoint(x: 0, y: 0), CGPoint(x: 66, y: 0), CGPoint(x: 0, y: 19)]
        )
        #expect(narrow.height == 34)
        // An item wider than the line still gets a line of its own.
        let tight = FlowLayout.frames(widths: [50, 300], in: 100, itemHeight: 15, gap: 16, lineGap: 4)
        #expect(tight.frames.map(\.minY) == [0, 19])
        #expect(FlowLayout.frames(widths: [], in: 100, itemHeight: 15, gap: 16, lineGap: 4).height == 0)
    }

    @MainActor @Test func theFilterFieldTakesWhatTheItemsBesideItLeaveAndTheRestGoUnderIt() {
        // Everything on one line: the field stretches, the items keep to the trailing edge.
        let one = NetworkToolView.barFrames(widths: [300, 130, 110], in: 1000)
        #expect(one.height == 34)
        #expect(one.frames.map(\.minY) == [5, 5, 5, 5])
        #expect(one.frames[0] == CGRect(x: 8, y: 5, width: 984 - 300 - 130 - 110 - 18, height: 24))
        #expect(one.frames[3].maxX == 992)
        #expect(one.frames[1].minX == one.frames[0].maxX + 6 && one.frames[2].minX == one.frames[1].maxX + 6)
        // The checkboxes do not fit beside the kinds: they go under, and the field takes the room.
        let two = NetworkToolView.barFrames(widths: [300, 130, 110], in: 480)
        #expect(two.frames[0] == CGRect(x: 8, y: 5, width: 464 - 306, height: 24))
        #expect(two.frames[1] == CGRect(x: 172, y: 5, width: 300, height: 24))
        #expect(two.frames[2] == CGRect(x: 8, y: 33, width: 130, height: 24))
        #expect(two.frames[3] == CGRect(x: 144, y: 33, width: 110, height: 24))
        #expect(two.height == 62)
        // Narrower than the kinds: the field has a line to itself.
        let three = NetworkToolView.barFrames(widths: [300, 130, 110], in: 320)
        #expect(three.frames[0] == CGRect(x: 8, y: 5, width: 304, height: 24))
        #expect(three.frames.map(\.minY) == [5, 33, 61, 61])
        // Beside the pane the list keeps its narrow width; when the pane would have less than it
        // needs, as in a panel at the side, the pane takes the list's place.
        #expect(NetworkToolView.listWidth(in: 1000) == 280)
        #expect(NetworkToolView.listWidth(in: 601) == 280)
        #expect(NetworkToolView.listWidth(in: 600) == 0)
        #expect(NetworkToolView.listWidth(in: 480) == 0)
    }
}
