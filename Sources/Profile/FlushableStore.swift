import Foundation

/// Lets a profile flush stores of any value type.
@MainActor protocol FlushableStore: AnyObject {
    func flush()
}

extension Store: FlushableStore {}
