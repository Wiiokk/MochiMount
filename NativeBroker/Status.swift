import Foundation
import Security

extension NativeBroker {
    // The broker is an implementation detail. Even another app run by this user
    // cannot configure, remove, or inspect a domain by spawning this executable.
    static func authorizedParent() -> Bool {
        var outer = Bundle.main.bundleURL
        for _ in 0..<4 { outer.deleteLastPathComponent() }
        var expected: SecStaticCode?
        var requirement: SecRequirement?
        var client: SecCode?
        var clientStatic: SecStaticCode?
        var path: CFURL?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: getppid())]
        guard outer.pathExtension == "app",
              SecStaticCodeCreateWithPath(outer as CFURL, [], &expected) == errSecSuccess, let expected,
              SecCodeCopyDesignatedRequirement(expected, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &client) == errSecSuccess, let client,
              SecCodeCheckValidity(client, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(client, [], &clientStatic) == errSecSuccess, let clientStatic,
              SecCodeCopyPath(clientStatic, [], &path) == errSecSuccess, let path else { return false }
        return (path as URL).resolvingSymlinksInPath().path == outer.resolvingSymlinksInPath().path
    }

    private static func readStatus() async throws -> BrokerStatusFrame<NativeBrokerRequest> {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    try BrokerStatusIO.receive(from: STDIN_FILENO, limit: BrokerStatusIO.requestLimit,
                        until: ProcessInfo.processInfo.systemUptime + BrokerStatusIO.idleLimit)
                })
            }
        }
    }

    /// Only the launching app can use this pair of anonymous pipes. Verify
    /// the caller again before every query, including after an in-place update.
    static func serveStatus(parent: pid_t) async throws {
        try BrokerStatusIO.prepare(STDIN_FILENO, writing: false)
        try BrokerStatusIO.prepare(STDOUT_FILENO, writing: true)
        var account: String?
        while getppid() == parent, parent > 1 {
            let frame = try await readStatus()
            guard frame.body.canReuseStatusPipe, account == nil || account == frame.body.account,
                  getppid() == parent, authorizedParent(), getppid() == parent else { exit(77) }
            account = frame.body.account
            // Covers an unavailable XPC service even if our parent is also
            // suspended. A partial response is never used on the next request.
            let deadline = ProcessInfo.processInfo.systemUptime + 35
            let timeout = DispatchWorkItem { exit(75) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 35, execute: timeout)
            defer { timeout.cancel() }
            let result: NativeBrokerReply
            do { result = try await execute(frame.body) }
            catch { result = NativeBrokerReply(error: error.localizedDescription) }
            guard getppid() == parent else { return }
            try BrokerStatusIO.send(BrokerStatusFrame(id: frame.id, body: result), to: STDOUT_FILENO,
                                    limit: BrokerStatusIO.replyLimit, until: deadline)
        }
    }
}
