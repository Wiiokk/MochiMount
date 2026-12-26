import Foundation

/// The helper has no domain or provider implementation. It exercises the real
/// parent-signature gate, pipes and lifecycle in an isolated signed app bundle.
@main enum NativeBroker {
    @MainActor static func execute(_ request: NativeBrokerRequest) async throws -> NativeBrokerReply {
        if request.account == "hang" { try await Task.sleep(for: .seconds(10)) }
        if request.account == "stop" { exit(0) }
        if request.account == "slow" { try await Task.sleep(for: .milliseconds(120)) }
        return NativeBrokerReply(root: URL(fileURLWithPath: "/mock/\(getpid())/\(request.operation.rawValue)"),
                                 activity: Data(repeating: 7, count: request.operation == .activity ? 262_144 : 0))
    }

    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == BrokerStatusIO.argument {
            guard authorizedParent() else { exit(77) }
            do { try await serveStatus(parent: getppid()) } catch { exit(0) }
            return
        }
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/Status.app/Contents/MacOS/KCloudDomainBroker")
        let channel = BrokerStatusChannel()
        @Sendable func pid(_ operation: NativeBrokerRequest.Operation, _ account: String, timeout: TimeInterval = 5) async throws -> Int32 {
            let hold: FinderTrashRequest? = operation == .protectedTrash ? .init(action: .checkHold) : nil
            let answer = try await channel.query(.init(operation: operation, account: account, trashRequest: hold),
                                                 executable: executable, timeout: timeout)
            guard let url = answer.root, url.lastPathComponent == operation.rawValue,
                  let pid = Int32(url.deletingLastPathComponent().lastPathComponent) else { throw BrokerStatusIO.Failure.malformed }
            if operation == .activity { precondition(answer.activity == Data(repeating: 7, count: 262_144)) }
            return pid
        }
        let capabilities: [String: Any] = ["CFBundleVersion": "36", "MochiStatusPipeVersion": 1]
        precondition(BrokerStatusIO.supported(by: capabilities, hostBuild: "36"))
        precondition(!BrokerStatusIO.supported(by: capabilities, hostBuild: "35"))
        precondition(!BrokerStatusIO.supported(by: ["CFBundleVersion": "36"], hostBuild: "36"))
        let first = try await pid(.activity, "a")
        print("verified pid", first)
        if CommandLine.arguments.contains("--exit-parent") { exit(0) }
        let queries: [NativeBrokerRequest.Operation] = [.activity,.state,.librarySnapshot,.protectedTrash]
        for _ in 0..<10 {
            try await withThrowingTaskGroup(of: Int32.self) { tasks in
                for op in queries + queries { tasks.addTask { try await pid(op, "a") } }
                for try await id in tasks { precondition(id == first) }
            }
        }
        for request in [NativeBrokerRequest(operation: .disable, account: "a"),
                        .init(operation: .state, account: "a", password: "dummy"),
                        .init(operation: .librarySnapshot, account: "a", refreshReadiness: true),
                        .init(operation: .protectedTrash, account: "a", trashRequest: .init(action: .checkHold, journal: Data())),
                        .init(operation: .protectedTrash, account: "a", trashRequest: .init(action: .rules))] {
            do { _ = try await channel.query(request, executable: executable); fatalError("mutation sent") }
            catch BrokerStatusIO.Failure.malformed {}
        }
        // Bypass the client filter to exercise the helper's independent check.
        let invalid = Process(), input = Pipe()
        invalid.executableURL = executable
        invalid.arguments = [BrokerStatusIO.argument]
        invalid.standardInput = input
        invalid.standardOutput = FileHandle.nullDevice
        try invalid.run()
        let fd = input.fileHandleForWriting.fileDescriptor
        try BrokerStatusIO.prepare(fd, writing: true)
        try BrokerStatusIO.send(BrokerStatusFrame(id: UUID(), body: NativeBrokerRequest(operation: .disable, account: "a")),
                                to: fd, limit: BrokerStatusIO.requestLimit, until: ProcessInfo.processInfo.systemUptime + 2)
        try input.fileHandleForWriting.close()
        invalid.waitUntilExit()
        precondition(invalid.terminationStatus == 77)
        let replacement = executable.appendingPathExtension("swap")
        try FileManager.default.copyItem(at: executable, to: replacement)
        guard rename(replacement.path, executable.path) == 0 else { throw BrokerStatusIO.Failure.lost }
        let replaced = try await pid(.state, "a")
        precondition(first != replaced)
        let second = try await pid(.state, "b")
        precondition(second != replaced)
        let began = ProcessInfo.processInfo.systemUptime
        do { _ = try await pid(.state, "hang", timeout: 0.5); fatalError("missing deadline") }
        catch BrokerStatusIO.Failure.timeout {}
        precondition(ProcessInfo.processInfo.systemUptime - began < 2)
        let paused = Task { try await pid(.state, "hang") }
        try await Task.sleep(for: .milliseconds(240))
        let queued = Task { try await pid(.state, "hang") }
        let queuedAt = ProcessInfo.processInfo.systemUptime
        do { _ = try await pid(.state, "hang", timeout: 0.15); fatalError("missing queued deadline") }
        catch BrokerStatusIO.Failure.timeout {}
        queued.cancel()
        do { _ = try await queued.value; fatalError("queued cancellation ignored") }
        catch is CancellationError {}
        precondition(ProcessInfo.processInfo.systemUptime - queuedAt < 1)
        paused.cancel()
        do { _ = try await paused.value; fatalError("not cancelled") }
        catch is CancellationError {}
        do { _ = try await pid(.state, "stop"); fatalError("ignored EOF") }
        catch BrokerStatusIO.Failure.lost {}
        let third = try await pid(.state, "b")
        precondition(second != third)
        try await withThrowingTaskGroup(of: Bool.self) { tasks in
            for _ in 0..<24 {
                tasks.addTask {
                    do { _ = try await pid(.state, "slow"); return true }
                    catch BrokerStatusIO.Failure.busy { return false }
                }
            }
            var successful = 0
            for try await ok in tasks where ok { successful += 1 }
            precondition(successful > 0 && successful <= 8)
        }
        print("Status channel: concurrent responses, read-only checks, account isolation, timeout, cancellation, EOF and backpressure OK")
    }
}
