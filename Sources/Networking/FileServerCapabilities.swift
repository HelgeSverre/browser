import Foundation

/// Capabilities advertised by an FTP or SFTP server at login.
///
/// FTP servers report extensions in reply to `FEAT` (RFC 2389). SFTP servers report
/// extension name/data pairs in the `SSH_FXP_VERSION` reply.
package struct FileServerCapabilities: Equatable, Sendable {
    /// Whether the server offers structured directory facts (`MLST`/`MLSD` on FTP, always on SFTP).
    package var listsFacts: Bool
    /// Whether transfers can resume from a byte offset (`REST STREAM` on FTP, always on SFTP).
    package var supportsResume: Bool
    /// Whether modification times can be set (`MFMT` on FTP, always on SFTP).
    package var supportsSetModifiedTime: Bool
    /// Whether free space can be queried (`AVBL` on FTP, `statvfs@openssh.com` on SFTP).
    package var supportsAvailableSpace: Bool
    /// Whether permissions can be changed (`SITE CHMOD` on FTP, always on SFTP).
    package var supportsChangePermissions: Bool
    /// Whether atomic POSIX rename is offered (`posix-rename@openssh.com` on SFTP).
    package var supportsPosixRename: Bool
    /// Whether server-side file copy is offered (`copy-data` on SFTP).
    package var supportsCopyData: Bool
    /// Normalized FTP `FEAT` entries (trimmed and uppercased). Empty for SFTP.
    package var features: Set<String>
    /// SFTP `SSH_FXP_VERSION` extension name-to-data pairs. Empty for FTP.
    package var extensions: [String: String]
    /// Negotiated SFTP protocol version, or `nil` for FTP.
    package var sftpVersion: UInt32?

    /// Default capabilities for an FTP server that does not support `FEAT`.
    package static let ftpDefault = FileServerCapabilities(
        listsFacts: false,
        supportsResume: false,
        supportsSetModifiedTime: false,
        supportsAvailableSpace: false,
        supportsChangePermissions: false,
        supportsPosixRename: false,
        supportsCopyData: false,
        features: [],
        extensions: [:],
        sftpVersion: nil
    )

    package init(
        listsFacts: Bool = false,
        supportsResume: Bool = false,
        supportsSetModifiedTime: Bool = false,
        supportsAvailableSpace: Bool = false,
        supportsChangePermissions: Bool = false,
        supportsPosixRename: Bool = false,
        supportsCopyData: Bool = false,
        features: Set<String> = [],
        extensions: [String: String] = [:],
        sftpVersion: UInt32? = nil
    ) {
        self.listsFacts = listsFacts
        self.supportsResume = supportsResume
        self.supportsSetModifiedTime = supportsSetModifiedTime
        self.supportsAvailableSpace = supportsAvailableSpace
        self.supportsChangePermissions = supportsChangePermissions
        self.supportsPosixRename = supportsPosixRename
        self.supportsCopyData = supportsCopyData
        self.features = features
        self.extensions = extensions
        self.sftpVersion = sftpVersion
    }

    /// Parses the body text of a positive FTP `FEAT` reply (`211`).
    package init(ftpFeaturesReply text: String) {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var parsed: Set<String> = []
        // RFC 2389 §3.2 indents every feature line with whitespace; header and footer lines are unindented.
        let indented = rawLines.filter { $0.first?.isWhitespace == true }
        let candidateLines =
            indented.isEmpty && rawLines.count > 2 ? rawLines.dropFirst().dropLast() : indented[...]
        for line in candidateLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !trimmed.isEmpty { parsed.insert(trimmed) }
        }
        let tokensByLine = parsed.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        func hasToken(_ name: String) -> Bool {
            tokensByLine.contains { $0.first == name }
        }
        func hasPair(_ first: String, _ second: String) -> Bool {
            tokensByLine.contains { $0.first == first && $0.dropFirst().contains(second) }
        }
        self.init(
            listsFacts: hasToken("MLST"),
            supportsResume: hasPair("REST", "STREAM"),
            supportsSetModifiedTime: hasToken("MFMT"),
            supportsAvailableSpace: hasToken("AVBL"),
            supportsChangePermissions: hasPair("SITE", "CHMOD"),
            supportsPosixRename: false,
            supportsCopyData: false,
            features: parsed,
            extensions: [:],
            sftpVersion: nil
        )
    }

    /// Creates capabilities from an SFTP `SSH_FXP_VERSION` reply.
    package init(sftpVersion: UInt32, extensions: [String: String]) {
        self.init(
            listsFacts: true,
            supportsResume: true,
            supportsSetModifiedTime: true,
            supportsAvailableSpace: extensions["statvfs@openssh.com"] != nil,
            supportsChangePermissions: true,
            supportsPosixRename: extensions["posix-rename@openssh.com"] != nil,
            supportsCopyData: extensions["copy-data"] != nil,
            features: [],
            extensions: extensions,
            sftpVersion: sftpVersion
        )
    }

    /// Whether an FTP `FEAT` line begins with the given feature token (case-insensitive).
    package func hasFeature(_ name: String) -> Bool {
        let target = name.uppercased()
        return features.contains { line in
            line.split(whereSeparator: \.isWhitespace).first.map(String.init) == target
        }
    }

    /// Whether an SFTP `SSH_FXP_VERSION` extension with the exact name was advertised.
    package func hasExtension(_ name: String) -> Bool {
        extensions[name] != nil
    }

    /// Maps advertised server capabilities to the protocol-agnostic `FileAction` set for `FilePlace`.
    package var fileActions: Set<FileAction> {
        var actions: Set<FileAction> = [
            .list, .open, .searchSubfolders,
            .download, .upload,
            .newFolder, .rename, .move, .delete,
        ]
        if listsFacts && sftpVersion == nil { actions.insert(.reportAccess) }
        if supportsAvailableSpace { actions.insert(.freeSpace) }
        if supportsResume { actions.insert(.resume) }
        if supportsSetModifiedTime { actions.insert(.preserveDate) }
        if supportsChangePermissions { actions.insert(.changePermissions) }
        if supportsCopyData { actions.insert(.duplicate) }
        return actions
    }
}
