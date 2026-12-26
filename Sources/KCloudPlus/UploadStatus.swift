import Foundation

/// An upload receipt is a dated fact, never a guarantee about the current file.
/// Every surface shows the newest relevant evidence for the same upload attempt.
struct UploadStatus: Equatable {
    let title: String
    let date: Date
    let needsAttention: Bool
    let contentVerified: Bool
    private let receipt: UploadConfirmation?
    var detail: String {
        guard let receipt else { return tr("历史记录未保存上传回执。") }
        let bytes = WorkspaceFormat.bytes(receipt.bytes)
        let time = receipt.confirmedAt.formatted(date: .abbreviated, time: .shortened)
        let method = receipt.contentVerifiedAt != nil ? tr("上传时已回读 SHA-256") : tr("上传时大小已确认")
        return tr("\(method) · \(bytes) · \(time)")
    }

    init?(receipt: UploadConfirmation?, check: UploadCloudCheck?) {
        let last = max(receipt?.confirmedAt ?? .distantPast, receipt?.contentVerifiedAt ?? .distantPast)
        if let check, check.checkedAt >= last {
            date = check.checkedAt
            contentVerified = check.result == .contentMatched
            switch check.result {
            case .contentMatched: title = tr("内容已验证"); needsAttention = false
            case .contentMismatch: title = tr("云端内容不一致"); needsAttention = true
            case .matched: title = tr("版本信息一致"); needsAttention = false
            case .sizeOnly: title = tr("仅大小一致"); needsAttention = false
            case .changed: title = tr("云端版本已变化"); needsAttention = true
            case .missing: title = tr("云端未找到"); needsAttention = true
            case .unavailable:
                needsAttention = true
                switch check.failure {
                case .authorization: title = tr("请检查云盘授权")
                case .transient: title = tr("连接中断，暂未核实")
                case .location: title = tr("暂时无法定位")
                case .incomplete: title = tr("云端大小未知")
                default: title = tr("暂时无法核实")
                }
            }
        } else if let receipt {
            title = receipt.contentVerifiedAt == nil ? tr("上传时大小一致") : tr("内容已验证")
            needsAttention = false
            date = last
            contentVerified = receipt.contentVerifiedAt != nil
        } else { return nil }
        self.receipt = receipt
    }
}

extension UploadCloudCheck {
    /// A later metadata-only response must not erase a known content mismatch.
    func superseding(_ previous: Self?) -> Self {
        guard let previous else { return self }
        if previous.checkedAt > checkedAt { return previous }
        if previous.result == .contentMismatch, result != .contentMatched, result != .contentMismatch {
            return previous
        }
        return self
    }

    static func failed(_ error: Error, finder: Bool, at date: Date = Date()) -> Self {
        let cause: Failure
        if ReconnectReason.recognizes(error) || (error as? DAVProbeError) == .http(403) {
            cause = .authorization
        } else if ConnectionRecoveryPolicy.isTransient(error) || error is URLError {
            cause = .transient
        } else if finder {
            cause = .location
        } else {
            cause = .unknown
        }
        return Self(result: .unavailable, checkedAt: date, name: nil, failure: cause)
    }
}
