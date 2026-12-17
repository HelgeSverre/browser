import Foundation
import Interface

/// The console of one document, as the shell reads it. A tab has a new feed for each document and
/// none for a page the shell draws itself. `ConsoleFeed+Page.swift` makes one from the engine's
/// console.
struct ConsoleFeed: Sendable {
    /// The entries kept, oldest first.
    var snapshot: @Sendable () -> [ConsoleMessage]
    /// Signals at once and then after each change. A reader takes `snapshot` on each signal.
    var updates: @Sendable () -> AsyncStream<Void>
    var clear: @Sendable () -> Void
    /// Runs code in the document. What was run and what came back arrive as entries of the feed,
    /// with origin input and result. Cancelling the task that waits stops the run. Nil while the
    /// engine cannot run code.
    var evaluate: (@Sendable (String) async -> Void)?
    /// One level of a value's own properties. Nil for a value of a document that is gone.
    var expand: (@Sendable (ConsoleMessage.Handle) async -> [ConsoleMessage.Property]?)?
    /// The names and stored kinds that complete an expression.
    var complete: (@Sendable (String) async -> [PromptCompletion])?
}
