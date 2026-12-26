import Foundation

/// Serial, bounded request/response transport for non-mutating status polls.
/// Writes and credential-bearing requests retain their one-shot processes.
final class BrokerStatusChannel: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MochiMount.broker-status", qos: .utility)
    private let admission = NSLock()
    private var pending = 0
    private var session: Session? // accessed on queue only

    // A queued request can be cancelled or expire before the serial worker
    // reaches it. Resolve its continuation once and keep its admission slot
    // occupied until the worker drains it, even during cancellation storms.
    private final class Query: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<NativeBrokerReply, Error>?
        private var finished = false

        func begin(_ reply: CheckedContinuation<NativeBrokerReply, Error>) -> Bool {
            lock.withLock {
                guard !finished else { return false }
                continuation = reply
                return true
            }
        }

        func finish(_ result: Result<NativeBrokerReply, Error>) {
            let reply = lock.withLock {
                finished = true
                defer { continuation = nil }
                return continuation
            }
            reply?.resume(with: result)
        }

        func isFinished() -> Bool { lock.withLock { finished } }
    }

    private final class Session {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let account: String
        let identity: AnyHashable
        let started = ProcessInfo.processInfo.systemUptime
        var lastUsed = ProcessInfo.processInfo.systemUptime

        init(executable: URL, identity: AnyHashable, account: String) throws {
            self.account = account
            self.identity = identity
            process.executableURL = executable
            process.arguments = [BrokerStatusIO.argument]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try BrokerStatusIO.prepare(input.fileHandleForWriting.fileDescriptor, writing: true)
            try BrokerStatusIO.prepare(output.fileHandleForReading.fileDescriptor, writing: false)
            try process.run()
        }

        deinit {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
    }

    func query(_ request: NativeBrokerRequest, executable: URL, timeout: TimeInterval = 30) async throws -> NativeBrokerReply {
        guard request.canReuseStatusPipe else { throw BrokerStatusIO.Failure.malformed }
        try Task.checkCancellation()
        let accepted = admission.withLock {
            guard pending < 8 else { return false }
            pending += 1
            return true
        }
        guard accepted else { throw BrokerStatusIO.Failure.busy }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let query = Query()
        return try await withTaskCancellationHandler {
            let result: NativeBrokerReply = try await withCheckedThrowingContinuation { continuation in
                guard query.begin(continuation) else {
                    admission.withLock { pending -= 1 }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak query] in
                    query?.finish(.failure(BrokerStatusIO.Failure.timeout))
                }
                queue.async { [self] in
                    let response = Result {
                        if query.isFinished() { throw CancellationError() }
                        guard ProcessInfo.processInfo.systemUptime < deadline else { throw BrokerStatusIO.Failure.timeout }
                        return try exchange(request, executable: executable, deadline: deadline, query: query)
                    }
                    admission.withLock { pending -= 1 }
                    query.finish(response)
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: { query.finish(.failure(CancellationError())) }
    }

    private func exchange(_ request: NativeBrokerRequest, executable: URL, deadline: TimeInterval,
                          query: Query) throws -> NativeBrokerReply {
        do {
            // Avoid a URL's cached file identifier after an atomic upgrade.
            let fresh = URL(fileURLWithPath: executable.path)
            guard let identity = try fresh.resourceValues(forKeys: [.fileResourceIdentifierKey])
                .fileResourceIdentifier as? AnyHashable else { throw BrokerStatusIO.Failure.lost }
            let now = ProcessInfo.processInfo.systemUptime
            if let prior = session, !prior.process.isRunning || prior.account != request.account ||
                prior.identity != identity || now - prior.lastUsed > 60 || now - prior.started > 1_800 {
                session = nil
            }
            if session == nil {
                session = try Session(executable: executable, identity: identity, account: request.account)
            }
            guard let current = session else { throw BrokerStatusIO.Failure.lost }
            let frame = BrokerStatusFrame(id: UUID(), body: request)
            try BrokerStatusIO.send(frame, to: current.input.fileHandleForWriting.fileDescriptor,
                                    limit: BrokerStatusIO.requestLimit, until: deadline, cancelled: query.isFinished)
            let reply: BrokerStatusFrame<NativeBrokerReply> = try BrokerStatusIO.receive(
                from: current.output.fileHandleForReading.fileDescriptor, limit: BrokerStatusIO.replyLimit,
                until: deadline, cancelled: query.isFinished)
            guard reply.id == frame.id else { throw BrokerStatusIO.Failure.malformed }
            current.lastUsed = ProcessInfo.processInfo.systemUptime
            return reply.body
        } catch {
            // Never feed a late, partial or previous-account response into the
            // next request. Future probes will establish a new connection.
            session = nil
            throw error
        }
    }
}
