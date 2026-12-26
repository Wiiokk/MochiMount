import CFNetwork
import Foundation
import Security
import Testing
@testable import KCloudPlus

struct ConnectionHealthTests {
    private var closedStream: [String: Any] {
        ["_kCFStreamErrorDomainKey": Int(kCFStreamErrorDomainSSL),
         "_kCFStreamErrorCodeKey": Int(errSSLClosedNoNotify)]
    }

    @Test func interruptedSecureProbeUsesTheExistingConnectionBackoff() {
        let cause = NSError(domain: kCFErrorDomainCFNetwork as String,
                            code: NSURLErrorSecureConnectionFailed, userInfo: closedStream)
        for details in [closedStream, [NSUnderlyingErrorKey: cause],
                        closedStream.merging([NSUnderlyingErrorKey: cause]) { _, v in v }] {
            let failure = DAVProbeError.connectionFailure(URLError(.secureConnectionFailed, userInfo: details))
            #expect(failure == .secureConnectionInterrupted)
            #expect(ConnectionRecoveryPolicy.isTransient(failure))
            #expect(!ConnectionRecoveryPolicy.needsAuthorization(failure))
        }
    }

    @Test func unknownOrContradictoryTLSDiagnosticsStayBlocked() {
        let certificateError = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        let conflictingCode = NSError(domain: kCFErrorDomainCFNetwork as String,
                                      code: NSURLErrorSecureConnectionFailed,
                                      userInfo: ["_kCFNetworkCFStreamSSLErrorOriginalValue": Int(errSSLBadCert)])
        let overrides: [[String: Any]] = [
            ["_kCFStreamErrorDomainKey": 1],
            ["_kCFStreamErrorCodeKey": Int(errSSLXCertChainInvalid)],
            [NSURLErrorFailingURLPeerTrustErrorKey: NSNull()],
            [NSUnderlyingErrorKey: certificateError],
            [NSUnderlyingErrorKey: conflictingCode],
            [NSUnderlyingErrorKey: NSError(domain: "NotCFNetwork", code: NSURLErrorSecureConnectionFailed)]
        ]
        let incomplete: [[String: Any]] = [[:], ["_kCFStreamErrorCodeKey": Int(errSSLClosedNoNotify)]]
        for details in incomplete + overrides.map({ closedStream.merging($0) { _, v in v } }) {
            let failure = DAVProbeError.connectionFailure(URLError(.secureConnectionFailed, userInfo: details))
            #expect(failure == .network(NSURLErrorSecureConnectionFailed))
            #expect(!ConnectionRecoveryPolicy.isTransient(failure))
        }
    }

    @Test func directTrustAndClientCertificateErrorsNeverTriggerAnAutomaticRetry() {
        let codes: [URLError.Code] = [.serverCertificateHasBadDate, .serverCertificateUntrusted,
                                      .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                                      .clientCertificateRejected, .clientCertificateRequired,
                                      .appTransportSecurityRequiresSecureConnection]
        for code in codes {
            let failure = DAVProbeError.connectionFailure(URLError(code, userInfo: closedStream))
            #expect(failure == .network(code.rawValue))
            #expect(!ConnectionRecoveryPolicy.isTransient(failure))
        }
    }

    @Test func startupRegistrationRetriesPreserveExplicitIntent() {
        typealias Retry = ConnectionRecoveryPolicy.FinderRecovery
        #expect(Retry(record: .paused, mounted: false, onLaunch: true, reconnect: true, starting: true) == .stop)
        #expect(Retry(record: .recovering, mounted: false, onLaunch: false, reconnect: false, starting: true) == .stop)
        #expect(Retry(record: nil, mounted: false, onLaunch: true, reconnect: true, starting: true) == .reconnect)
        #expect(Retry(record: .recovering, mounted: false, onLaunch: false, reconnect: true, starting: true) == .reconnect)
        #expect(Retry(record: .attached, mounted: false, onLaunch: false, reconnect: true, starting: true) == .inspect)
        #expect(Retry(record: nil, mounted: false, onLaunch: true, reconnect: true, starting: false) == .inspect)
    }

    @Test func reenteringCredentialsIsNotTheSuggestedFixForTransportFailures() {
        #expect(ConnectionRecoveryPolicy.needsAuthorization(DAVProbeError.http(403)))
        #expect(ConnectionRecoveryPolicy.needsAuthorization(DAVProbeError.http(401)))
        #expect(!ConnectionRecoveryPolicy.needsAuthorization(DAVProbeError.network(NSURLErrorServerCertificateUntrusted)))
        #expect(!ConnectionRecoveryPolicy.needsAuthorization(DAVProbeError.network(NSURLErrorTimedOut)))
    }

    @Test func testConsecutiveTransientFailuresBackOffAndResetAfterSuccess() {
        var policy = ConnectionRecoveryPolicy()
        var now = Date(timeIntervalSince1970: 0)
        for delay in [15, 30, 60, 120, 240, 480, 900, 900, 900] {
            let next = policy.retryDate(after: now)
            #expect(next.timeIntervalSince(now) == Double(delay))
            now = next
        }
        policy.reset()
        #expect(policy.retryDate(after: now).timeIntervalSince(now) == 15)
    }

    @Test func configuredIntervalOnlyControlsRegularHealthChecks() {
        let now = Date(timeIntervalSince1970: 1_000)
        let regular = ConnectionRecoveryPolicy.CheckSchedule(soon: false, retryAt: nil, mounted: true)
        let retry = ConnectionRecoveryPolicy.CheckSchedule(soon: false, retryAt: now.addingTimeInterval(30), mounted: true)
        let settling = ConnectionRecoveryPolicy.CheckSchedule(soon: true, retryAt: nil, mounted: true)
        let missing = ConnectionRecoveryPolicy.CheckSchedule(soon: false, retryAt: nil, mounted: false)
        #expect(regular == .regular && retry != .regular && settling != .regular && missing != .regular)
        for seconds in [60, 180, 600] {
            #expect(regular.delay(from: now, healthIntervalSeconds: seconds) == Double(seconds))
            #expect(retry.delay(from: now.addingTimeInterval(10), healthIntervalSeconds: seconds) == 20)
            #expect(settling.delay(from: now, healthIntervalSeconds: seconds) == 3)
            #expect(missing.delay(from: now, healthIntervalSeconds: seconds) == 3)
        }
    }

    @Test func testManualEjectAndUnexplainedDisappearanceStayUnmounted() {
        for previous: MountIntent? in [nil, .attached, .paused, .recovering] {
            #expect(ConnectionRecoveryPolicy.afterDisappearance(previous: previous, ejectAnnounced: true, reconnect: true) == .paused)
        }
        #expect(ConnectionRecoveryPolicy.afterDisappearance(previous: .attached, ejectAnnounced: false, reconnect: true) == .paused)
        #expect(ConnectionRecoveryPolicy.afterDisappearance(previous: .recovering, ejectAnnounced: false, reconnect: true) == .recovering)
        #expect(ConnectionRecoveryPolicy.afterDisappearance(previous: .recovering, ejectAnnounced: false, reconnect: false) == .paused)
    }

    @Test func testRestartRestoresConfirmedRecoveryAndHonorsEject() {
        func wants(_ previous: MountIntent?, mounted: Bool = false, onLaunch: Bool = false, reconnect: Bool = true) -> Bool {
            ConnectionRecoveryPolicy.wantsMountOnLaunch(record: previous, mounted: mounted, onLaunch: onLaunch, reconnect: reconnect)
        }
        #expect(wants(.recovering))
        #expect(!wants(.recovering, reconnect: false))
        #expect(!wants(.attached))
        #expect(!wants(.paused, onLaunch: true))
        #expect(wants(nil, onLaunch: true))
        #expect(!wants(.recovering, mounted: true, onLaunch: true))
    }

    @Test func trackedMountRecognizesTruncatedKernelURLOnlyAtItsDedicatedLoopbackPort() {
        let origin = "http://127.0.0.1:58702"
        #expect(MountRelay.isKernelSource(origin + "/webdav/KCloud-%E9%AA%8C%E6%94%B6-2f7565d15d56/Finder-Check-45F3178", forPort: 58702))
        #expect(MountRelay.isKernelSource(origin + "/webdav/%E9%A", forPort: 58702))
        #expect(!MountRelay.isKernelSource(origin + "/webdav", forPort: 5870))
        #expect(!MountRelay.isKernelSource(origin + "@other.host/webdav", forPort: 58702))
        #expect(!MountRelay.isKernelSource("http://127.0.0.2:58702/webdav", forPort: 58702))
    }

    @Test func testAuthCertificateAndPathFailuresRequireUserAction() {
        let permanent: [DAVProbeError] = [.http(401), .http(403), .http(404), .invalidCredentials, .redirect,
                                          .network(NSURLErrorServerCertificateUntrusted)]
        let temporary: [DAVProbeError] = [.http(408), .http(429), .http(503), .network(NSURLErrorTimedOut),
                                          .network(NSURLErrorNotConnectedToInternet), .network(NSURLErrorCannotFindHost)]
        #expect(permanent.allSatisfy { !ConnectionRecoveryPolicy.isTransient($0) })
        #expect(temporary.allSatisfy { ConnectionRecoveryPolicy.isTransient($0) })
    }

    @Test func testExistingProfilesEnableRecoveryWithoutFabricatingAnIntent() throws {
        let old = Data(#"{"mount":{"volumeName":"DAV","directory":"/tmp","readOnly":true,"mountOnLaunch":false}}"#.utf8)
        let config = try JSONDecoder().decode(AppConfiguration.self, from: old)
        #expect(config.mount.reconnectAfterInterruption)
        #expect(config.intentRecord == nil)
    }
}
