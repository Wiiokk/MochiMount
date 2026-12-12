import Foundation

struct FinderOfflineSnapshot: Codable, Sendable {
    var folders: [FinderOfflineFolder] = []
    var scanning = true
    var checkedAt: Date?
    var error: String?
}

struct FinderOfflineFolder: Codable, Identifiable, Sendable {
    struct Detail: Codable, Identifiable, Sendable {
        var id: String { (targetsParent ? "p" : "i") + target + "/" + path }
        let target: String
        let targetsParent: Bool
        let path: String
        let message: String
        let canRetry: Bool
        let isProblem: Bool
    }

    let id: String
    let name: String
    var keepUntil: Date?
    var finished = false
    var files = 0
    var ready = 0
    var knownBytes: Int64 = 0
    var readyBytes: Int64 = 0
    var unknownSizes = 0
    var unreadDirectories = 0
    var waitingDirectories = 0
    var problems = 0
    var detailCount = 0
    var details: [Detail] = []
    // The detail preview is truncated independently. Keep a bounded batch of
    // identities, never paths, for Finder to revalidate at request time.
    private(set) var pendingTargets: [String]?
    var retryTargets: [String] {
        guard finished else { return [] }
        var seen = Set<String>()
        let targets = pendingTargets ?? details.filter { $0.canRetry && !$0.targetsParent }.map(\.target)
        return targets.filter { seen.insert($0).inserted }
    }
    var readinessPercent: Int? {
        guard finished, unreadDirectories == 0 else { return nil }
        if isReady { return 100 }
        return files > 0 ? min(99, Int(100 * Double(ready) / Double(files))) : nil
    }

    var isReady: Bool {
        finished && ready == files && unreadDirectories == 0 && waitingDirectories == 0 && problems == 0
    }

    var bytesComplete: Bool { finished && unknownSizes == 0 && unreadDirectories == 0 }
    var remainingBytes: Int64 { knownBytes - readyBytes }

    mutating func file(bytes: Int64?, available: Bool) {
        files += 1
        if available { ready += 1 }
        guard let bytes, bytes >= 0 else { unknownSizes += 1; return }
        let sum = knownBytes.addingReportingOverflow(bytes)
        guard !sum.overflow else { unknownSizes += 1; return }
        knownBytes = sum.partialValue
        if available { readyBytes += bytes }
    }

    mutating func detail(id: String, targetsParent: Bool = false, path: String, message: String, retry: Bool, problem: Bool) {
        detailCount += 1
        if retry && !targetsParent && (pendingTargets?.count ?? 0) < 256 {
            if pendingTargets == nil { pendingTargets = [] }
            pendingTargets?.append(id)
        }
        if problem { problems += 1 }
        let detail = Detail(target: id, targetsParent: targetsParent, path: path, message: message, canRetry: retry, isProblem: problem)
        // Keep the IPC response bounded on large trees. Errors take precedence over queued downloads.
        if details.count < 32 { details.append(detail) }
        else if problem, let index = details.lastIndex(where: { !$0.isProblem }) { details[index] = detail }
    }
}
