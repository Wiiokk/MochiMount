import Foundation

@MainActor enum NativeProviderHost {
    private static let broker = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/123云盘.app")

    private static func send(_ request: NativeBrokerRequest) async throws -> NativeBrokerReply {
        guard let executable = Bundle(url: broker)?.executableURL else {
            throw CloudFailure("当前构建未包含原生访达组件，请打开完整的 MochiMount 应用。")
        }
        // Launch Services discovers the nested application and its extension when MochiMount opens.
        return try await Task.detached(priority: .utility) {
            let input = Pipe(), output = Pipe()
            let task = Process()
            task.executableURL = executable
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            let payload = try JSONEncoder().encode(request)
            guard payload.count <= 1_048_576 else { throw CloudFailure("访达配置请求过长。") }
            try task.run()
            let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
            // Preserving locally modified documents during removal can take longer than a status query.
            let timeoutSeconds: TimeInterval = request.operation == .disable ? 180 : 30
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
            defer {
                timeout.cancel()
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                if task.isRunning { task.terminate() }
            }
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try input.fileHandleForWriting.write(contentsOf: payload)
            try input.fileHandleForWriting.close()
            var data = Data()
            while let part = try output.fileHandleForReading.read(upToCount: 65_536), !part.isEmpty {
                data.append(part)
                guard data.count <= 8 * 1024 * 1024 else { throw CloudFailure("访达组件返回的信息过长。") }
            }
            task.waitUntilExit()
            guard task.terminationStatus == 0, !data.isEmpty else { throw CloudFailure("访达组件未能完成请求，请重新打开 MochiMount。") }
            let reply = try JSONDecoder().decode(NativeBrokerReply.self, from: data)
            if let error = reply.error { throw CloudFailure(error) }
            return reply
        }.value
    }

    static func state(account: String) async throws -> (root: URL?, enabled: Bool) {
        guard Bundle(url: broker) != nil else { return (nil, false) }
        let response = try await send(.init(operation: .state, account: account))
        return (response.root, response.flag)
    }
    static func enable(account: String, endpoint: URL) async throws -> URL {
        guard let root = try await send(.init(operation: .enable, account: account, endpoint: endpoint)).root else {
            throw CloudFailure("系统未能创建访达位置。")
        }
        return root
    }
    static func configure(account: String, username: String, password: String, readOnly: Bool = false) async throws {
        _ = try await send(.init(operation: .configure, account: account, username: username, password: password, readOnly: readOnly))
    }
    static func configured(account: String) async throws -> Bool { try await send(.init(operation: .configured, account: account)).flag }
    static func disable(account: String) async throws {
        guard Bundle(url: broker) != nil else { return }
        _ = try await send(.init(operation: .disable, account: account))
    }
    static func refresh(account: String) async throws { _ = try await send(.init(operation: .refresh, account: account)) }
    static func prune(account: String, maxAgeHours: Int) async throws {
        _ = try await send(.init(operation: .prune, account: account, maxAgeHours: maxAgeHours))
    }
    static func activity(account: String) async throws -> Data? { try await send(.init(operation: .activity, account: account)).activity }
    static func open(account: String) async throws { _ = try await send(.init(operation: .open, account: account)) }
}
