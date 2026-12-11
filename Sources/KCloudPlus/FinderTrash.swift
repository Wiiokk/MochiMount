import Foundation

struct FinderTrashRequest: Codable, Sendable {
    enum Action: String, Codable { case list, unprotect, restore }
    let action: Action
    var id: UUID?
}

struct FinderTrashFolder: Codable, Identifiable, Sendable {
    let id: UUID
    var item: String
    var path: [String]
    var anchorSuffix: [String]?
}

struct FinderTrashItem: Codable, Identifiable, Sendable {
    let id: UUID
    let path: [String]
    let directory: Bool
    let deleted: Date
    let expires: Date
    let ready: Bool
    let detail: String?
}

struct FinderTrashSnapshot: Codable, Sendable {
    static let days = 7
    let folders: [FinderTrashFolder]
    let items: [FinderTrashItem]
    var latest: FinderTrashItem? { items.first { $0.ready && $0.expires > Date() } }
}
