import Foundation

enum ConnectionHealth: Equatable {
    case idle, checking, healthy, offline, recovering, needsAttention

    var title: String {
        switch self {
        case .idle: return tr("待连接")
        case .checking: return tr("正在检查")
        case .healthy: return tr("连接正常")
        case .offline: return tr("网络离线")
        case .recovering: return tr("等待恢复")
        case .needsAttention: return tr("需要处理")
        }
    }
}

enum MountIntent: String, Codable {
    case attached, recovering, paused
}

struct MountIntentRecord: Codable, Equatable {
    let credentialID: String
    let mountPath: String
    let readOnly: Bool
    let intent: MountIntent
}

struct ConnectionRecoveryPolicy {
    enum CheckSchedule: Equatable {
        case settle
        case regular
        case retry(Date)

        init(soon: Bool, retryAt: Date?, mounted: Bool) {
            if soon { self = .settle }
            else if let retryAt { self = .retry(retryAt) }
            else { self = mounted ? .regular : .settle }
        }

        func delay(from now: Date, healthIntervalSeconds: Int) -> TimeInterval {
            switch self {
            case .settle: return 3
            case .regular: return TimeInterval(healthIntervalSeconds)
            case .retry(let date): return max(0, date.timeIntervalSince(now))
            }
        }
    }
    private(set) var failures = 0

    mutating func retryDate(after now: Date) -> Date {
        let delays: [TimeInterval] = [15, 30, 60, 120, 240, 480, 900]
        let delay = delays[min(failures, delays.count - 1)]
        failures = min(failures + 1, delays.count)
        return now.addingTimeInterval(delay)
    }

    mutating func reset() { failures = 0 }

    static func wantsMountOnLaunch(record: MountIntent?, mounted: Bool, onLaunch: Bool, reconnect: Bool) -> Bool {
        guard !mounted, record != .paused else { return false }
        return onLaunch || (record == .recovering && reconnect)
    }

    /// A failed status query is not evidence that the domain went missing.
    /// Only re-create a location the user explicitly asked us to bring back.
    enum FinderRecovery: Equatable {
        case stop, inspect, reconnect

        init(record: MountIntent?, mounted: Bool, onLaunch: Bool, reconnect: Bool, starting: Bool) {
            guard record != .paused, reconnect else { self = .stop; return }
            if mounted || record == .recovering || (starting && onLaunch) {
                self = .reconnect
            } else {
                self = .inspect
            }
        }
    }

    static func needsAuthorization(_ error: Error) -> Bool {
        switch error as? DAVProbeError {
        case .invalidCredentials, .http(401), .http(403): true
        default: false
        }
    }

    static func afterDisappearance(previous: MountIntent?, ejectAnnounced: Bool, reconnect: Bool) -> MountIntent {
        previous == .recovering && !ejectAnnounced && reconnect ? .recovering : .paused
    }

    static func isTransient(_ error: Error) -> Bool {
        switch error as? DAVProbeError {
        case .secureConnectionInterrupted, .http(408), .http(425), .http(429), .http(500...599): return true
        case .network(let code):
            return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                    NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
                    NSURLErrorResourceUnavailable, NSURLErrorDataNotAllowed].contains(code)
        default: return MountService.isTransient(error)
        }
    }
}
