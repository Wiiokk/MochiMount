import Foundation

/// Keep the visible state, lamp and primary action in agreement, including during reconnects.
enum HomeConnection: Equatable {
    case setup, authorize, repair, enable, approve, ready(ConnectionHealth)

    init(configured: Bool, authorizationFailed: Bool, needsRepair: Bool, registered: Bool,
         enabled: Bool, health: ConnectionHealth) {
        if !configured { self = .setup }
        else if authorizationFailed { self = .authorize }
        else if needsRepair || health == .needsAttention { self = .repair }
        else if enabled { self = .ready(health) }
        else { self = registered ? .approve : .enable }
    }

    var action: String {
        switch self {
        case .setup: "连接 123云盘"
        case .authorize: "重新验证授权"
        case .repair: "重新检查连接"
        case .enable: "启用访达位置"
        case .approve: "前往访达启用"
        case .ready: "在访达中打开"
        }
    }

    var label: String {
        switch self {
        case .setup: "尚未连接"
        case .authorize: "需验证授权"
        case .repair: "需要检查"
        case .enable: "等待启用"
        case .approve: "等待授权"
        case .ready(.idle): "访达已启用"
        case .ready(let health): health.title
        }
    }

    var needsAttention: Bool {
        switch self {
        case .authorize, .repair, .ready(.offline), .ready(.recovering), .ready(.needsAttention): true
        default: false
        }
    }
}

/// A status belongs to the current attempt. A size match is not a content verification.
struct TransferPresentation {
    let symbol: String
    let title: String
    let evidence: UploadStatus?
    let warning: Bool
    let verified: Bool

    init(job: CloudTransferItem, status: UploadStatus?) {
        let complete = job.transfersBytes && job.isUpload && job.state == .succeeded
        evidence = complete ? status : nil
        warning = (job.state == .failed && !job.recoveredFailure) || job.needsFileReview || evidence?.needsAttention == true
        verified = !warning && evidence?.contentVerified == true
        if warning { symbol = "exclamationmark.triangle" }
        else if verified { symbol = "checkmark.seal.fill" }
        else {
            switch job.state {
            case .queued: symbol = "clock"
            case .paused: symbol = "pause.circle"
            case .cancelled: symbol = "xmark.circle"
            case .running: symbol = "arrow.left.arrow.right"
            default: symbol = evidence != nil || job.canCheckUpload ? "doc.text" : "checkmark"
            }
        }
        if let evidence, evidence.needsAttention { title = evidence.title }
        else if complete, let review = job.reviewTitle { title = review }
        else if let evidence { title = evidence.title }
        else if complete && job.canCheckUpload { title = "未保存回执" }
        else { title = job.stage }
    }
}
