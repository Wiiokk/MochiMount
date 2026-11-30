import Foundation

struct SyncIssue: Identifiable, Equatable {
    let id: String
    let name: String
    let sourceTitle: String
    let operationTitle: String
    let date: Date
    let reason: String
    var canRetry = false
    var canReveal = false
    var canOpenConflict = false
    var isAuthorization = false
    let eventKey: String
    let notificationGroup: String
    let jobID: UUID?
}

struct ClearedSyncIssue: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let sourceTitle: String
    let operationTitle: String
    let date: Date
    let reason: String
    let clearedAt: Date?

    init(_ issue: SyncIssue, clearedAt: Date?) {
        id = issue.eventKey
        name = issue.name
        sourceTitle = issue.sourceTitle
        operationTitle = issue.operationTitle
        date = issue.date
        reason = issue.reason
        self.clearedAt = clearedAt
    }
}

struct ClearedSyncIssueLog: Codable {
    var records: [ClearedSyncIssue] = []
    var previousKeys: Set<String> = []
    var keys: Set<String> { previousKeys.union(records.map(\.id)) }

    mutating func insert(_ records: [ClearedSyncIssue]) {
        let ids = Set(records.map(\.id))
        self.records.removeAll { ids.contains($0.id) }
        self.records.insert(contentsOf: records, at: 0)
        previousKeys.subtract(ids)
        if self.records.count > 400 {
            previousKeys.formUnion(self.records.dropFirst(400).map(\.id))
            self.records.removeLast(self.records.count - 400)
        }
    }
}

struct IssueNotificationThrottle {
    private var nextAllowed: [String: Date] = [:]

    mutating func admits(_ group: String, now: Date) -> Bool {
        nextAllowed = nextAllowed.filter { $0.value > now }
        guard nextAllowed[group] == nil else { return false }
        nextAllowed[group] = now.addingTimeInterval(300)
        return true
    }

    mutating func reset() { nextAllowed.removeAll() }
}
