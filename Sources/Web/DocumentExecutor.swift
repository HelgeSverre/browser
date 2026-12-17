import Foundation
import Synchronization

/// Document tasks can run a long chain of guest calls before yielding. Use
/// a shared pool with room for the interpreter and its native stack guard.
/// A preference keeps the Swift task, its cancellation and actor isolation.
package final class DocumentExecutor: TaskExecutor {
    package static let shared = DocumentExecutor()

    private struct Queue {
        var incoming: [UnownedJob] = []
        var outgoing: [UnownedJob] = []

        mutating func take() -> UnownedJob {
            if outgoing.isEmpty {
                swap(&incoming, &outgoing)
                outgoing.reverse()
            }
            return outgoing.removeLast()
        }
    }

    private let jobs = Mutex(Queue())
    private let available = DispatchSemaphore(value: 0)

    private init() {
        for _ in 0..<min(4, ProcessInfo.processInfo.activeProcessorCount) {
            let thread = Thread { [self] in
                while true {
                    available.wait()
                    let job = jobs.withLock { $0.take() }
                    autoreleasepool {
                        job.runSynchronously(on: asUnownedTaskExecutor())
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
        let pending = UnownedJob(job)
        jobs.withLock { $0.incoming.append(pending) }
        available.signal()
    }
}
