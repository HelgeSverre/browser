import Foundation
import Networking

extension BrowserTab {
    /// Returns the mutation backend for `place`. Remote backends arrive in #2079.
    func makeFileMutationBackend(for place: FilePlace?) -> (any FileMutationBackend)? {
        guard let place, place.isLocal else { return nil }
        return LocalFileMutations()
    }
}
