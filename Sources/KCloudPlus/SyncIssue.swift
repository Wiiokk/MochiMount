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
    var isHistorical = false
    // Never group by filename alone, or treat a refused request as a receipt.
    struct FolderAttempt: Hashable {
        let parent: String
        let source: String

        func includesEarlierRetry(_ other: Self, name: String, otherName: String,
                                  date: Date, otherDate: Date) -> Bool {
            // An inode can be reused. Limit to a short burst, the identical
            // spelling, and events already present at the time of the clear.
            self == other && name.utf8.elementsEqual(otherName.utf8)
                && (0...300).contains(date.timeIntervalSince(otherDate))
        }
    }
    var folderAttempt: FolderAttempt?
    let eventKey: String
    let notificationGroup: String
    let jobID: UUID?
}

/// A historical note is still visible and searchable. This classification
/// never changes a receipt, a transfer result, or the user's cleared list.
struct FinderHistoryCandidate: Hashable {
    let id: UUID
    let updated: Date
    let operation: String

    init?(id: UUID, updated: Date, operation: String?, reason: String, hasContent: Bool,
          hasSource: Bool, canRetry: Bool, needsReview: Bool, isAuthorization: Bool,
          repaired: Date?, now: Date) {
        guard !hasContent, !hasSource, !canRetry, !needsReview,
              now.timeIntervalSince(updated) >= 86_400, let operation else { return nil }
        if isAuthorization {
            guard let repaired, updated <= repaired, repaired <= now else { return nil }
        }
        switch operation {
        case "metadata", "rename": break
        case "createFolder":
            // No matching name can prove a directory upload succeeded.
            guard reason.hasPrefix("目标文件夹中已有同名项目") else { return nil }
        default: return nil
        }
        self.id = id
        self.updated = updated
        self.operation = operation
    }

    var explanation: String {
        switch operation {
        case "createFolder": tr("当时已有同名项目。请核对文件夹内容，仅凭名称无法确认整包上传。")
        case "rename": tr("当时未能确认改名结果。请在访达中核对当前名称。")
        default: tr("当时未能确认文件信息更新。请在访达中核对标签和其他属性。")
        }
    }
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
