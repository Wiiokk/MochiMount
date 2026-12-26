import Foundation

@MainActor enum NativeProviderHost {
    private static let broker = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/123云盘.app")
    private static let status = BrokerStatusChannel()

    private static func send(_ request: NativeBrokerRequest) async throws -> NativeBrokerReply {
        guard let bundle = Bundle(url: broker), let executable = bundle.executableURL else {
            throw CloudFailure(tr("当前构建未包含原生访达组件，请打开完整的 MochiMount 应用。"))
        }
        try Task.checkCancellation()
        if request.canReuseStatusPipe, BrokerStatusIO.supported(by: bundle.infoDictionary,
            hostBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String) {
            let reply = try await status.query(request, executable: executable)
            if let error = reply.error { throw CloudFailure(error) }
            return reply
        }
        // Launch Services discovers the nested application and its extension when MochiMount opens.
        let execution = BrokerExecution()
        let work = Task.detached(priority: .utility) {
            let input = Pipe(), output = Pipe()
            let task = Process()
            task.executableURL = executable
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            let payload = try JSONEncoder().encode(request)
            guard payload.count <= 1_048_576 else { throw CloudFailure(tr("访达配置请求过长。")) }
            try execution.start(task)
            let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
            // Preserving locally modified documents during removal can take longer than a status query.
            let timeoutSeconds: TimeInterval = [.applyDeadline, .protectedTrash, .disable, .diskUsage, .prune, .inspectUploadCopies, .releaseUploadCopies]
                .contains(request.operation) || (request.operation == .librarySnapshot && request.refreshReadiness == true) ? 180 : 30
            let readsContents = request.cacheTool?.readsContents == true || request.operation == .releaseUploadCopies ||
                (request.operation == .protectedTrash && request.trashRequest?.readsContents == true)
            let limit = readsContents ? 7 * 24 * 3600 + 15 : timeoutSeconds
            DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: timeout)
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
                guard data.count <= 8 * 1024 * 1024 else { throw CloudFailure(tr("访达组件返回的信息过长。")) }
            }
            task.waitUntilExit()
            guard task.terminationStatus == 0, !data.isEmpty else { throw CloudFailure(tr("访达组件未能完成请求，请重新打开 MochiMount。")) }
            let reply = try JSONDecoder().decode(NativeBrokerReply.self, from: data)
            if let error = reply.error { throw CloudFailure(error) }
            return reply
        }
        return try await withTaskCancellationHandler {
            let response = try await work.value
            try Task.checkCancellation()
            return response
        } onCancel: {
            if request.operation == .cacheTool || request.operation == .releaseUploadCopies || request.operation == .pinSelection {
                work.cancel()
                execution.cancel()
            }
        }
    }

    static func state(account: String) async throws -> (root: URL?, enabled: Bool) {
        guard Bundle(url: broker) != nil else { return (nil, false) }
        let response = try await send(.init(operation: .state, account: account))
        return (response.root, response.flag)
    }
    static func protectedTrash(account: String, _ request: FinderTrashRequest) async throws -> FinderTrashSnapshot {
        guard let result = try await send(.init(operation: .protectedTrash, account: account, trashRequest: request)).trashSnapshot else {
            throw CloudFailure(tr("访达尚未返回最近删除记录。"))
        }
        return result
    }
    static func archiveVersion(account: String, original: URL, parked: URL, proof: Data) async throws -> Bool {
        let result = try await protectedTrash(account: account, .init(action: .archiveVersion, original: original, parked: parked, proof: proof))
        guard let archived = result.archivedVersion else { throw CloudFailure(tr("未收到历史版本保存凭据，请保留恢复副本。")) }
        return archived
    }
    static func enhancedVerification(account: String, endpoint: URL, remote: URL) async throws -> Bool {
        try DAVFiles.validateTarget(remote, under: endpoint)
        let path = Array(remote.pathComponents.dropFirst(endpoint.pathComponents.count))
        let rules = try await protectedTrash(account: account, .init(action: .rules))
        if let vault = rules.reservedDirectory, path.first == vault {
            throw CloudFailure(tr("无法写入 MochiMount 恢复目录。请选用其他位置。"))
        }
        return rules.requiresVerification(path)
    }
    static func runtimeBuild(account: String) async throws -> MochiBuild? {
        try await send(.init(operation: .runtimeBuild, account: account)).runtimeBuild
    }
    static func enable(account: String, endpoint: URL) async throws -> URL {
        guard let root = try await send(.init(operation: .enable, account: account, endpoint: endpoint)).root else {
            throw CloudFailure(tr("系统未能创建访达位置。"))
        }
        return root
    }
    static func configure(account: String, username: String, password: String, readOnly: Bool = false) async throws {
        _ = try await send(.init(operation: .configure, account: account, username: username, password: password, readOnly: readOnly))
    }
    static func configured(account: String) async throws -> Bool { try await send(.init(operation: .configured, account: account)).flag }
    static func disable(account: String) async throws {
        guard Bundle(url: broker) != nil else { throw CloudFailure(tr("访达组件缺失，无法确认位置状态。请使用完整的 MochiMount.app。")) }
        _ = try await send(.init(operation: .disable, account: account))
    }
    static func refresh(account: String) async throws { _ = try await send(.init(operation: .refresh, account: account)) }
    static func prune(account: String, maxAgeHours: Int, reserveGiB: Int = 0) async throws {
        _ = try await send(.init(operation: .prune, account: account, maxAgeHours: maxAgeHours, reserveGiB: reserveGiB))
    }
    static func cacheTool(account: String, _ input: CacheToolRequest) async throws -> CacheToolResult {
        guard let report = try await send(.init(operation: .cacheTool, account: account, cacheTool: input)).cacheResult else {
            throw CloudFailure(tr("访达未返回缓存处理结果。"))
        }
        return report
    }
    static func offlineReadiness(account: String, refresh: Bool, localOnly: Bool = false) async throws -> FinderOfflineSnapshot {
        guard let snapshot = try await send(.init(operation: localOnly ? .offlineLocal : .offlineReadiness, account: account, refreshReadiness: refresh)).offlineReadiness else {
            throw CloudFailure(tr("访达尚未返回文件夹离线状态。"))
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
    static func library(account: String, includeIndex: Bool) async throws -> LibrarySnapshot {
        guard let result = try await send(.init(operation: .librarySnapshot, account: account, refreshReadiness: includeIndex)).librarySnapshot
        else { throw CloudFailure(tr("请检查访达扩展是否已更新。")) }
        return result
    }
    static func activity(account: String) async throws -> Data? { try await send(.init(operation: .activity, account: account)).activity }
    static func reviewPriorChanges(account: String, ids: Set<UUID>) async throws -> PendingReview {
        guard let report = try await send(.init(operation: .reviewPriorChanges, account: account,
                                                transferIDs: Array(ids))).pendingReview,
              report.valid(for: ids) else { throw CloudFailure(tr("访达未能核对这些记录。")) }
        return report
    }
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
            throw CloudFailure(tr("访达没有返回文件位置。"))
        }
        return pair
    }
    static func pinSelection(account: String, ticket: UUID) async throws -> FinderPinSelection {
        guard let selection = try await send(.init(operation: .pinSelection, account: account, transferID: ticket)).pinSelection else {
            throw CloudFailure(tr("访达未返回选中的项目。"))
        }
        return selection
    }

    static func setDeadline(account: String, ticket: UUID, until: Date) async throws {
        _ = try await send(.init(operation: .applyDeadline, account: account, transferID: ticket, keepUntil: until))
    }

    static func verificationTarget(account: String, ticket: UUID) async throws -> FinderVerificationTarget {
        guard let target = try await send(.init(operation: .verificationTarget, account: account, transferID: ticket)).verificationTarget else {
            throw CloudFailure(tr("访达未返回选中的文件。"))
        }
        return target
    }

    static func checkUpload(account: String, id: UUID) async throws -> UploadCloudCheck {
        guard let result = try await send(.init(operation: .verifyUpload, account: account, transferID: id)).uploadCheck else {
            throw CloudFailure(tr("访达未返回核对结果。"))
        }
        return result
    }
    static func uploadCopies(account: String, ids: [UUID], release: Bool) async throws -> [UploadCopyResult] {
        try await send(.init(operation: release ? .releaseUploadCopies : .inspectUploadCopies, account: account,
                             transferIDs: ids)).uploadCopies ?? []
    }
}


private final class BrokerExecution: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(_ task: Process) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try task.run()
            process = task
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
    }
}
