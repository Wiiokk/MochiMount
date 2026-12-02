import Foundation

struct UploadBatch: Identifiable, Codable, Equatable {
    enum Origin: String, Codable { case app, finder }
    enum Result: String, Codable {
        case waiting, uploading, verified, completed, failed, review, cancelled, archived

        init(state: CloudTransferState, confirmed: Bool, needsReview: Bool, archived: Bool) {
            if state.isTerminal && (state == .failed || needsReview) && archived {
                self = .archived
                return
            }
            switch state {
            case .queued, .paused: self = .waiting
            case .running: self = .uploading
            case .failed: self = .failed
            case .succeeded: self = needsReview ? .review : (confirmed ? .verified : .completed)
            case .cancelled: self = needsReview ? .review : .cancelled
            }
        }

        var needsAttention: Bool { self == .failed || self == .review }
        var inProgress: Bool { self == .waiting || self == .uploading }
        var title: String {
            switch self {
            case .waiting: "等待中"
            case .uploading: "进行中"
            case .verified: "云端已确认"
            case .completed: "已处理"
            case .failed: "待处理"
            case .review: "待核对"
            case .cancelled: "已取消"
            case .archived: "已清除"
            }
        }
    }

    struct Item: Identifiable, Codable, Equatable {
        let id: UUID
        let name: String
        var result: Result
        let date: Date
        let detail: String
        let folderID: String?
    }

    struct Observation {
        let item: Item
        let batchID: UUID?
        let target: String
        let targetName: String
        let origin: Origin
        let updated: Date
        let resolvedBy: UUID?
    }

    let id: UUID
    let origin: Origin
    let target: String
    let targetName: String
    let began: Date
    var updated: Date
    var items: [Item]

    var pendingCount: Int { items.count(where: { $0.result.inProgress }) }
    var needsAttentionCount: Int { items.count(where: { $0.result.needsAttention }) }
    var summary: String {
        let counts = items.reduce(into: [Result: Int]()) { $0[$1.result, default: 0] += 1 }
        let order: [Result] = [.review, .failed, .verified, .waiting, .uploading, .cancelled, .completed, .archived]
        let parts = order.compactMap { result -> String? in
            guard let count = counts[result], count > 0 else { return nil }
            return "\(count) 项\(result.title)"
        }
        return parts.joined(separator: " · ")
    }

    static func merging(_ observations: [Observation], into saved: [Self]) -> [Self] {
        var batches = saved
        var known = [UUID: Int]()
        var folders = [String: Int]()
        for (index, batch) in batches.enumerated() {
            for item in batch.items {
                known[item.id] = index
                if let folder = item.folderID { folders[folder] = index }
            }
        }
        let byRetry = observations.reduce(into: [UUID: UUID]()) { linked, observation in
            if let replacement = observation.resolvedBy { linked[replacement] = observation.item.id }
        }
        let superseded = Set(observations.lazy.filter { $0.resolvedBy != nil }.map { $0.item.id })
        for observation in observations.sorted(by: { $0.item.date < $1.item.date }) {
            let item = observation.item
            let replaces = byRetry[item.id].flatMap { known[$0] }
            let appBatch = observation.batchID.flatMap { id in batches.firstIndex { $0.id == id } }
            let related = observation.origin == .finder ? batches.indices.last(where: { index in
                let batch = batches[index]
                return batch.origin == .finder && (batch.target == observation.target || folders[observation.target] == index)
                    && item.date >= batch.began && item.date.timeIntervalSince(batch.updated) < 60
            }) : nil
            let index: Int
            if let existing = known[item.id] ?? replaces ?? appBatch ?? related {
                index = existing
            } else {
                index = batches.count
                batches.append(.init(id: observation.batchID ?? item.id, origin: observation.origin, target: observation.target,
                                     targetName: observation.targetName, began: item.date, updated: observation.updated, items: []))
            }
            known[item.id] = index
            if let folder = item.folderID { folders[folder] = index }
            batches[index].updated = max(batches[index].updated, observation.updated)
            if let slot = batches[index].items.firstIndex(where: { $0.id == item.id }) {
                batches[index].items[slot] = item
            } else {
                batches[index].items.append(item)
            }
        }
        // Managed observations contain the complete local queue. A deleted failure
        // keeps its receipt, but no longer has a source that can be retried.
        let managedIDs = Set(observations.lazy.filter { $0.origin == .app }.map { $0.item.id })
        for index in batches.indices {
            if batches[index].origin == .app {
                for slot in batches[index].items.indices {
                    let item = batches[index].items[slot]
                    if item.result.needsAttention && !managedIDs.contains(item.id) {
                        batches[index].items[slot].result = .archived
                    }
                }
            }
            batches[index].items.removeAll { superseded.contains($0.id) }
        }
        let nonempty = batches.filter { !$0.items.isEmpty }.sorted { $0.updated > $1.updated }
        var receipts = 0
        return nonempty.filter {
            if $0.pendingCount > 0 || $0.needsAttentionCount > 0 { return true }
            receipts += 1
            return receipts <= 40
        }
    }
}
