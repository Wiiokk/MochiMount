import Foundation

/// A provider snapshot is not a transfer receipt. In particular, a pending
/// change can be inbound. Do not infer the direction from the item count.
struct FinderQueueHealth: Equatable {
    enum State: Equatable {
        case unknown, empty, waiting, checking, blocked, stalled, uploadError, readError
    }

    private(set) var report: PendingReview?
    private(set) var state: State = .unknown
    private(set) var checkedUptime: TimeInterval?
    private(set) var failures = 0
    private(set) var nextProbe: TimeInterval = 0
    private(set) var recoveredAt: Date?
    private(set) var recoveredFolders = 0
    private var stationarySince: TimeInterval?
    private var observedProblem = false

    /// First contact often precedes the transfer log. An earlier queue-only
    /// result must not suppress the first review of a newly available log.
    func due(at uptime: TimeInterval, historyReady: Bool, hasNewCandidates: Bool) -> Bool {
        uptime >= nextProbe || (historyReady && hasNewCandidates && failures == 0)
    }

    var warning: Bool { [.blocked, .stalled, .uploadError, .readError].contains(state) }
    var canNotify: Bool { warning && (state != .readError || failures >= 3) }
    var complete: Bool { failures == 0 && state == .empty && report?.pending == 0 }

    func recentAndEmpty(at uptime: TimeInterval) -> Bool {
        guard complete, let checkedUptime else { return false }
        return (0..<15).contains(uptime - checkedUptime)
    }

    mutating func fail(at uptime: TimeInterval) {
        failures = min(failures + 1, 6)
        state = failures == 1 ? .unknown : .readError
        stationarySince = nil
        observedProblem = observedProblem || warning
        nextProbe = uptime + [15, 30, 60, 120, 240, 300][failures - 1]
    }

    mutating func accept(_ info: PendingReview, at uptime: TimeInterval, active: Bool) {
        let previous = report
        let sameSet = info.membershipStamp != nil && previous?.membershipStamp == info.membershipStamp &&
            previous?.pending == info.pending && (checkedUptime.map { (0...150).contains(uptime - $0) } ?? false)
        checkedUptime = uptime
        report = info
        failures = 0
        if active || info.pending == 0 || info.uploading > 0 || info.uploadErrors > 0 {
            stationarySince = nil
        } else if !sameSet || stationarySince == nil {
            stationarySince = uptime
        }
        let stalled = sameSet && stationarySince.map { uptime - $0 >= 180 } == true
        if info.pending == 0 {
            state = .empty
            if observedProblem || info.repair?.kind == .restored {
                recoveredAt = info.checkedAt
                recoveredFolders = info.repair?.kind == .restored ? (info.repair?.count ?? 0) : 0
            }
            observedProblem = false
        } else if info.uploadErrors > 0 {
            state = .uploadError
        } else if info.uploading > 0 || active {
            state = .waiting
        } else if info.repair?.kind == .insufficientEvidence || info.repair?.kind == .oversized {
            state = .blocked
        } else if stalled {
            state = .stalled
        } else if info.repair?.kind == .checking || info.repair?.kind == .restored {
            state = .checking
        } else {
            state = .waiting
        }
        observedProblem = observedProblem || warning || info.repair?.kind == .restored
        // Limit complete system enumerations. A changed membership gets one
        // early follow-up to pick up the result of a background check.
        nextProbe = uptime + (info.pending == 0 ? 180 : !sameSet && !active ? 20 : 60)
    }

    var title: String {
        guard let report, failures == 0 else {
            return failures == 0 ? tr("等待核对访达队列") : tr("暂时无法读取访达队列")
        }
        switch state {
        case .empty: return tr("访达队列已清空")
        case .unknown, .readError: return tr("等待核对访达队列")
        case .blocked: return tr("有 \(report.pending) 项待同步，自动修复已暂停")
        case .stalled: return tr("\(report.pending) 项待同步超过 3 分钟")
        case .uploadError: return tr("访达有 \(report.uploadErrors) 项上传异常")
        case .waiting, .checking: return tr("访达有 \(report.pending) 项待同步")
        }
    }

    var detail: String {
        if failures > 0 {
            let prior = report.map { tr("上次待同步 \($0.pending) 项。") } ?? ""
            return prior + tr("已保留记录，稍后自动重查。")
        }
        guard let report else { return tr("连接就绪后自动检查。") }
        if report.pending == 0 {
            if let recoveredAt, (0..<3600).contains(report.checkedAt.timeIntervalSince(recoveredAt)) {
                let time = recoveredAt.formatted(date: .omitted, time: .shortened)
                return recoveredFolders > 0 ? tr("\(time) 已恢复 \(recoveredFolders) 个目录关联，访达复查通过。") :
                    tr("\(time) 已复查，系统待办已清空。")
            }
            return tr("当前没有待同步项。上传结果请查看传输回执。")
        }
        if report.uploadErrors > 0 { return tr("查看传输记录核对原件。不会自动覆盖或重传失败文件。") }
        if report.uploading > 0 { return tr("其中 \(report.uploading) 项正在上传，完成后自动复查。") }
        switch report.repair?.kind {
        case .insufficientEvidence: return tr("缺少目录身份凭据。请核对本机与云端目录，暂不改动文件。")
        case .oversized: return tr("待核对范围过大，已保留原记录，稍后复查。")
        case .restored: return tr("已恢复目录关联，正在等待访达确认。")
        case .checking: return tr("正在比对目录信息，不上传或删除文件。")
        case .unavailable: return tr("暂时无法核对目录，保留原记录，稍后自动重查。")
        case .changed: return tr("检查期间目录有变化，稍后重新核对。")
        case .busy: return tr("访达正在处理其他操作，空闲后重新检查。")
        default:
            return state == .stalled ? tr("多次检查仍是同一批项目。请在访达查看同步状态，程序会继续复查。") :
                tr("包含访达与云端之间的双向变化，稍后自动复查。")
        }
    }
}
