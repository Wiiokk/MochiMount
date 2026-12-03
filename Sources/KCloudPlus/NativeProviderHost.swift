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
            let timeoutSeconds: TimeInterval = [.disable, .diskUsage, .prune, .inspectUploadCopies, .releaseUploadCopies]
                .contains(request.operation) ? 180 : 30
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
    static func runtimeBuild(account: String) async throws -> MochiBuild? {
        try await send(.init(operation: .runtimeBuild, account: account)).runtimeBuild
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
    static func prune(account: String, maxAgeHours: Int, reserveGiB: Int = 0) async throws {
        _ = try await send(.init(operation: .prune, account: account, maxAgeHours: maxAgeHours, reserveGiB: reserveGiB))
    }
    static func offlineReadiness(account: String, refresh: Bool) async throws -> FinderOfflineSnapshot {
        guard let snapshot = try await send(.init(operation: .offlineReadiness, account: account, refreshReadiness: refresh)).offlineReadiness else {
            throw CloudFailure("访达尚未返回文件夹离线状态。")
        }
        return snapshot
    }
    static func offlineTarget(account: String, folder: String, item: String, retry: Bool) async throws {
        _ = try await send(.init(operation: retry ? .retryOfflineItem : .revealOfflineItem, account: account,
                                 offlineFolder: folder, offlineItem: item))
    }
    static func diskUsage(account: String) async throws -> CacheDiskUsage? {
        try await send(.init(operation: .diskUsage, account: account)).diskUsage
    }
    static func activity(account: String) async throws -> Data? { try await send(.init(operation: .activity, account: account)).activity }
    static func cancelDownload(account: String, id: UUID) async throws {
        _ = try await send(.init(operation: .cancelDownload, account: account, transferID: id))
    }
    static func open(account: String) async throws { _ = try await send(.init(operation: .open, account: account)) }
    static func revealIssue(account: String, job: UUID, conflict: Bool) async throws {
        _ = try await send(.init(operation: .revealIssue, account: account, transferID: job, revealConflict: conflict))
    }
    static func retryIssue(account: String, job: UUID) async throws {
        _ = try await send(.init(operation: .retryIssue, account: account, transferID: job))
    }
    static func conflictLocations(account: String, id: UUID) async throws -> ConflictLocations {
        guard let pair = try await send(.init(operation: .conflictLocations, account: account, transferID: id)).conflictLocations else {
            throw CloudFailure("访达没有返回文件位置。")
        }
        return pair
    }
    static func verificationTarget(account: String, ticket: UUID) async throws -> FinderVerificationTarget {
        guard let target = try await send(.init(operation: .verificationTarget, account: account, transferID: ticket)).verificationTarget else {
            throw CloudFailure("访达未返回选中的文件。")
        }
        return target
    }

    static func checkUpload(account: String, id: UUID) async throws -> UploadCloudCheck {
        guard let result = try await send(.init(operation: .verifyUpload, account: account, transferID: id)).uploadCheck else {
            throw CloudFailure("访达未返回核对结果。")
        }
        return result
    }
    static func uploadCopies(account: String, ids: [UUID], release: Bool) async throws -> [UploadCopyResult] {
        try await send(.init(operation: release ? .releaseUploadCopies : .inspectUploadCopies, account: account,
                             transferIDs: ids)).uploadCopies ?? []
    }
}
