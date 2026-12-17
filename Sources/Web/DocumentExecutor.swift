import Foundation
import Synchronization
// Swift 6.4 emits strong references to the macOS 26 SerialExecutor witness
// isIsolatingCurrentContext. Remove weak linking when those references are
// back-deployed correctly or the minimum deployment target reaches macOS 26.
@_weakLinked import _Concurrency

/// Document tasks can run a long chain of guest calls before yielding. Use
/// a shared pool with room for the interpreter and its native stack guard.
/// A preference keeps the Swift task, its cancellation and actor isolation.
package final class DocumentExecutor: TaskExecutor {
    package static let shared = DocumentExecutor()

    private struct Queue<Element: Sendable>: Sendable {
        var incoming: [Element] = []
        var outgoing: [Element] = []

        var isEmpty: Bool { incoming.isEmpty && outgoing.isEmpty }

        mutating func take() -> Element {
            if outgoing.isEmpty {
                swap(&incoming, &outgoing)
                outgoing.reverse()
            }
            return outgoing.removeLast()
        }
    }

    /// Jobs on a contended actor may be drained by another caller's executor,
    /// regardless of the original task preference. Give each document actor a
    /// serial executor that admits one job at a time to the shared pool.
    package final class Serial: SerialExecutor {
        private struct State: Sendable {
            var running = false
            var waiting = Queue<UnownedJob>()
        }

        private let state = Mutex(State())
        package init() {}

        package func enqueue(_ job: consuming ExecutorJob) {
            let next = UnownedJob(job)
            let start = state.withLock { state in
                if state.running {
                    state.waiting.incoming.append(next)
                    return false
                }
                state.running = true
                return true
            }
            if start { DocumentExecutor.shared.submit(next, on: self) }
        }

        fileprivate func run(_ job: UnownedJob) {
            job.runSynchronously(on: asUnownedSerialExecutor())
            let next = state.withLock { state -> UnownedJob? in
                if !state.waiting.isEmpty { return state.waiting.take() }
                state.running = false
                return nil
            }
            if let next { DocumentExecutor.shared.submit(next, on: self) }
        }
    }

    private let jobs = Mutex(Queue<(UnownedJob, Serial?)>())
    private let available = DispatchSemaphore(value: 0)

    private init() {
        for _ in 0..<min(4, ProcessInfo.processInfo.activeProcessorCount) {
            let thread = Thread { [self] in
                while true {
                    available.wait()
                    let (job, serial) = jobs.withLock { $0.take() }
                    autoreleasepool {
                        if let serial {
                            serial.run(job)
                        } else {
                            job.runSynchronously(on: asUnownedTaskExecutor())
                        }
                    }
                }
            }
            thread.name = "Document execution"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 * 1024 * 1024
            thread.start()
        }
    }

    package func enqueue(_ job: consuming ExecutorJob) {
        submit(UnownedJob(job), on: nil)
    }

    private func submit(_ job: UnownedJob, on serial: Serial?) {
        jobs.withLock { $0.incoming.append((job, serial)) }
        available.signal()
    }
}
