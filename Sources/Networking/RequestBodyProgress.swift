/// How much of a request body the transport has sent on the current hop.
package struct RequestBodyProgress: Sendable {
    package private(set) var sent = 0
    /// Fetch §4.7 also ends a body that is null, such as after a redirect to GET.
    package private(set) var finished = false

    package init() {}

    init(sent: Int, finished: Bool) {
        self.sent = sent
        self.finished = finished
    }

    /// A redirect that repeats the body starts its count again. The total never goes back.
    package mutating func merge(_ next: RequestBodyProgress) {
        sent = max(sent, next.sent)
        finished = finished || next.finished
    }
}
