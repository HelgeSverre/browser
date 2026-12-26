import Foundation
import Networking

extension BrowserTab {
    /// Returns the mutation backend for `place`: local filesystem or pooled FTP/FTPS/SFTP server.
    func makeFileMutationBackend(for place: FilePlace?) -> (any FileMutationBackend)? {
        guard let place else { return nil }
        return place.isLocal ? LocalFileMutations() : makeFileServerMutationBackend()
    }
}
