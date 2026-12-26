import Foundation

struct FinderTrashRequest: Codable, Sendable {
    enum Action: String, Codable {
        case pauseWrites, resumeWrites, checkOverwrite, lockVersion, unlockVersion
        case list, rules, checkHold, unprotect, restore, enableVerification, disableVerification
        case configureHistory, archiveVersion, extend, exportJournal, importJournal, importRules, progress, summary, preview
    }
    var readsContents: Bool { action == .restore || action == .archiveVersion || action == .importJournal }
    let action: Action
    var id: UUID?
    var parent: [String]?
    var rename: Bool?
    var history: FinderVersionPolicy?
    var original: URL?
    var parked: URL?
    var proof: Data?
    var importedFolders: [FinderTrashFolder]?
    var journal: Data?
    var zeroReplacement: Bool?
    var allowOnce: Bool?
}

struct FinderSafetyHold: Codable, Identifiable, Sendable {
    enum Event: String, Codable, Sendable {
        case pause = "手动暂停访达写入"
        case remove = "短时间内大量删除"
        case overwrite = "短时间内大量覆盖"
        case suffix = "短时间内集中变更扩展名"
        case empty = "将用空文件替换非空文件"
        case tree = "删除包含大量项目的目录"
    }
    let id: UUID
    let date: Date
    let event: Event
    let path: [String]
    let count: Int
    var reason: String { MochiLanguage.label(event.rawValue) }
    var pausesAllWrites: Bool { event != .tree }
    var singleException: Bool { event == .empty || event == .tree }
}

struct FinderVersionPolicy: Codable, Sendable, Equatable {
    var count = 3
    var days = 7
    var limitGiB = 5
    var valid: Bool { [3, 5, 10].contains(count) && [7, 14, 30, 90].contains(days) && [1, 5, 10, 50, 100].contains(limitGiB) }
}

struct FinderTrashProgress: Codable, Sendable {
    let updated: Date
    let name: String
    let read: Int64
    let total: Int64?
}


struct FinderTrashFolder: Codable, Identifiable, Sendable {
    let id: UUID
    var item: String
    var path: [String]
    var anchorSuffix: [String]?
    // New uploads opt into readback. Replacement commits always verify the final file.
    var enhancedVerification: Bool?
    var history: FinderVersionPolicy?
}

struct FinderTrashItem: Codable, Identifiable, Sendable {
    let id: UUID
    let path: [String]
    let directory: Bool
    let deleted: Date
    let expires: Date
    let ready: Bool
    let detail: String?
    var bytes: Int64?
    var isVersion: Bool?
    var canExtend: Bool?
    var lockedVersion: Bool?
    var managedElsewhere: Bool?
    var digest: Data?
}

struct FinderTrashSnapshot: Codable, Sendable {
    static let days = 7
    let folders: [FinderTrashFolder]
    let items: [FinderTrashItem]
    var reservedDirectory: String?
    var archivedVersion: Bool?
    var previewURL: URL?
    var previewDigest: Data?
    var restoredPath: [String]?
    var journal: Data?
    var progress: FinderTrashProgress?
    var safetyHold: FinderSafetyHold?
    var globalWriteHold: FinderSafetyHold? {
        guard let hold = safetyHold, hold.pausesAllWrites else { return nil }
        return hold
    }
    var latest: FinderTrashItem? { items.first { $0.isVersion != true && $0.ready && $0.expires > Date() } }

    func versionRule(for path: [String]) -> FinderTrashFolder? {
        folders.filter { $0.history?.valid == true && path.starts(with: $0.path) }
            .max { $0.path.count < $1.path.count }
    }

    func protects(_ path: [String], directory: Bool) -> Bool {
        !path.isEmpty && folders.contains {
            path.starts(with: $0.path) || (directory && $0.path.starts(with: path))
        }
    }

    func requiresVerification(_ path: [String]) -> Bool {
        folders.contains { $0.enhancedVerification == true && path.starts(with: $0.path) }
    }
}
