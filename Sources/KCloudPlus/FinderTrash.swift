import Foundation

struct FinderTrashRequest: Codable, Sendable {
    enum Action: String, Codable { case list, rules, unprotect, restore, enableVerification, disableVerification }
    let action: Action
    var id: UUID?
}

struct FinderTrashFolder: Codable, Identifiable, Sendable {
    let id: UUID
    var item: String
    var path: [String]
    var anchorSuffix: [String]?
    // Absent on pre-0.8 journals. Reading back entire files is always opt-in.
    var enhancedVerification: Bool?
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
}

struct FinderTrashSnapshot: Codable, Sendable {
    static let days = 7
    let folders: [FinderTrashFolder]
    let items: [FinderTrashItem]
    var reservedDirectory: String?
    var latest: FinderTrashItem? { items.first { $0.ready && $0.expires > Date() } }

    func protects(_ path: [String], directory: Bool) -> Bool {
        !path.isEmpty && folders.contains {
            path.starts(with: $0.path) || (directory && $0.path.starts(with: path))
        }
    }

    func requiresVerification(_ path: [String]) -> Bool {
        folders.contains { $0.enhancedVerification == true && path.starts(with: $0.path) }
    }
}
