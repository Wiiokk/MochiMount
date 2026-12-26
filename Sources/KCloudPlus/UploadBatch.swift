import Foundation

struct UploadBatch: Identifiable, Codable, Equatable {
    enum Origin: String, Codable { case app, finder }
    enum Result: String, Codable {
        case waiting, uploading, verified, completed, failed, review, cancelled, archived, unknown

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

        var needsAttention: Bool { self == .failed || self == .review || self == .unknown }
        var inProgress: Bool { self == .waiting || self == .uploading }
        var title: String {
            switch self {
            case .waiting: tr("等待中")
            case .uploading: tr("进行中")
            case .verified: tr("有上传回执")
            case .unknown: tr("状态待核实")
            case .completed: tr("已处理")
            case .failed: tr("待处理")
            case .review: tr("待核对")
            case .cancelled: tr("已取消")
            case .archived: tr("已清除")
            }
        }
    }

    struct Item: Identifiable, Codable, Equatable {
        let id: UUID
        let name: String
        var result: Result
        let date: Date
        var detail: String
        let folderID: String?
        var missingSince: Date? = nil
        var evidenceTitle: String? = nil
        var statusTitle: String { evidenceTitle ?? result.title }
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
        let folders = items.count { $0.folderID != nil && $0.result == .completed }
        let counts = items.reduce(into: [Result: Int]()) { $0[$1.result, default: 0] += 1 }
        let order: [Result] = [.unknown, .review, .failed, .uploading, .waiting, .verified, .completed, .cancelled, .archived]
        var parts = order.compactMap { result -> String? in
            let count = (counts[result] ?? 0) - (result == .completed ? folders : 0)
            guard count > 0 else { return nil }
            return "\(count) " + (result == .verified ? tr("个文件") : tr("项")) + result.title
        }
        if folders > 0 { parts.append(tr("\(folders) 个文件夹已处理")) }
        return parts.joined(separator: tr(" · "))
    }

    static func merging(_ observations: [Observation], into saved: [Self], at now: Date = Date(),
                        finderSnapshot: Bool = true, retained: Set<UUID> = []) -> [Self] {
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
        let finderIDs = Set(observations.lazy.filter { $0.origin == .finder }.map(\.item.id))
        for index in batches.indices {
            // Reconcile only against a decoded snapshot. A slow or unavailable extension
            // must never be interpreted as a successful upload or a deleted cloud file.
            if batches[index].origin == .finder && finderSnapshot {
                for slot in batches[index].items.indices {
                    let item = batches[index].items[slot]
                    guard item.result.inProgress, !finderIDs.contains(item.id) else { continue }
                    let missing = min(now, item.missingSince ?? now)
                    batches[index].items[slot].missingSince = missing
                    if now.timeIntervalSince(missing) >= 45 || now.timeIntervalSince(batches[index].updated) > 300 {
                        batches[index].items[slot].result = .unknown
                        batches[index].items[slot].detail = tr("访达未再返回这项任务。请检查云端副本，再决定是否重传。")
                    }
                }
            }
            if batches[index].origin == .app {
                for slot in batches[index].items.indices {
                    let item = batches[index].items[slot]
                    if item.result.needsAttention && item.evidenceTitle == nil && !managedIDs.contains(item.id) {
                        batches[index].items[slot].result = .archived
                    }
                }
            }
            batches[index].items.removeAll { superseded.contains($0.id) }
        }
        let nonempty = batches.filter { !$0.items.isEmpty }.sorted { $0.updated > $1.updated }
        var receipts = 0
        return nonempty.filter {
            if retained.contains($0.id) || $0.pendingCount > 0 || $0.needsAttentionCount > 0 { return true }
            receipts += 1
            return receipts <= 40
        }
    }
}
