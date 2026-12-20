import Foundation

/// Isolated local-first directory layout for LifePrism on iOS (excluded from iCloud/iTunes backup).
public struct LifePrismDataPaths: Sendable, Equatable {
    public let rootURL: URL
    public let dbURL: URL
    public let mediaDirURL: URL
    public let sessionRootURL: URL
    public let sessionSnapshotsDirURL: URL
    public let sessionChatDirURL: URL
    public let sessionConflictsDirURL: URL
    public let voiceTempDirURL: URL

    public init(rootURL: URL, excludeFromBackup: Bool = true) throws {
        let fm = FileManager.default
        var mutableRoot = rootURL
        try fm.createDirectory(at: mutableRoot, withIntermediateDirectories: true)
        if excludeFromBackup {
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? mutableRoot.setResourceValues(resourceValues)
        }

        self.rootURL = mutableRoot
        self.dbURL = mutableRoot.appendingPathComponent("lifeprism.db", isDirectory: false)
        self.mediaDirURL = mutableRoot.appendingPathComponent("media", isDirectory: true)
        self.sessionRootURL = mutableRoot.appendingPathComponent("session", isDirectory: true)
        self.sessionSnapshotsDirURL = sessionRootURL.appendingPathComponent("snapshots", isDirectory: true)
        self.sessionChatDirURL = sessionRootURL.appendingPathComponent("chat", isDirectory: true)
        self.sessionConflictsDirURL = sessionRootURL.appendingPathComponent("conflicts", isDirectory: true)
        self.voiceTempDirURL = mutableRoot.appendingPathComponent("voice_tmp", isDirectory: true)

        for dir in [mediaDirURL, sessionRootURL, sessionSnapshotsDirURL, sessionChatDirURL, sessionConflictsDirURL, voiceTempDirURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    public static func defaultApplicationSupport() throws -> LifePrismDataPaths {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dataDir = appSupport.appendingPathComponent("LifePrism", isDirectory: true)
        return try LifePrismDataPaths(rootURL: dataDir, excludeFromBackup: true)
    }
}
