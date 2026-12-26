import AppKit
import Foundation

struct CloudFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@main enum NativeBroker {
    @MainActor static func execute(_ request: NativeBrokerRequest) async throws -> NativeBrokerReply {
        var response = NativeBrokerReply()
        let account = request.account
        guard !account.isEmpty else { throw CloudFailure(tr("缺少访达账号标识。")) }
        switch request.operation {
        case .offlineLocal:
            response.offlineReadiness = try await DomainManager.providerResponse(account: account) { proxy, reply in
                proxy.offlineLocal(refresh: request.refreshReadiness == true, reply: reply)
            }
        case .cacheTool:
            guard let input = request.cacheTool else { throw CloudFailure(tr("缺少缓存操作参数。")) }
            let payload = try JSONEncoder().encode(input)
            response.cacheResult = try await DomainManager.providerResponse(account: account, timeout: input.readsContents ? 7 * 24 * 3600 : 23) { proxy, reply in
                proxy.cacheTool(request: payload, reply: reply)
            }
        case .offlineReadiness:
            response.offlineReadiness = try await DomainManager.offlineReadiness(account: account, refresh: request.refreshReadiness == true)
        case .revealOfflineItem, .retryOfflineItem:
            guard let folder = request.offlineFolder, let item = request.offlineItem else { throw CloudFailure(tr("缺少离线项目标识。")) }
            try await DomainManager.offlineTarget(account: account, folder: folder, item: item, retry: request.operation == .retryOfflineItem)
        case .pinSelection:
            guard let ticket = request.transferID else { throw CloudFailure(tr("缺少访达选择。")) }
            response.pinSelection = try await DomainManager.providerResponse(account: account) { proxy, reply in
                proxy.pinSelection(ticket: ticket.uuidString, reply: reply)
            }
        case .applyDeadline:
            guard let ticket = request.transferID, let until = request.keepUntil, until > Date(),
                  let domain = try await DomainManager.domain(account), domain.userEnabled else { throw CloudFailure(tr("所选位置或日期已失效。")) }
            try await DomainManager.message(domain, timeout: 165) { proxy, reply in
                proxy.retentionAction(identifier: ticket.uuidString, action: "keepUntil/" + String(until.timeIntervalSince1970), reply: reply)
            }
        case .protectedTrash:
            guard let input = request.trashRequest else { throw CloudFailure(tr("缺少删除保护请求。")) }
            let bytes = try JSONEncoder().encode(input)
            let timeout: TimeInterval = input.action == .checkHold ? 23 : (input.readsContents ? 7 * 24 * 3600 : 165)
            response.trashSnapshot = try await DomainManager.providerResponse(account: account, timeout: timeout) { proxy, reply in
                proxy.protectedTrash(request: bytes, reply: reply)
            }
        case .librarySnapshot:
            response.librarySnapshot = try await DomainManager.providerResponse(account: account, timeout: request.refreshReadiness == true ? 165 : 23) { proxy, reply in
                proxy.librarySnapshot(includeIndex: request.refreshReadiness == true, reply: reply)
            }
        case .runtimeBuild: response.runtimeBuild = try await DomainManager.runtimeBuild(account: account)
        case .state:
            let state = try await DomainManager.state(account: account)
            response.root = state.root
            response.flag = state.enabled
        case .enable:
            guard let endpoint = request.endpoint else { throw CloudFailure(tr("缺少云盘地址。")) }
            response.root = try await DomainManager.enable(account: account, endpoint: endpoint)
        case .configure:
            guard let username = request.username, let password = request.password else { throw CloudFailure(tr("缺少应用密码。")) }
            try await DomainManager.configure(account: account, username: username, password: password, readOnly: request.readOnly)
        case .configured: response.flag = try await DomainManager.configured(account: account)
        case .disable: try await DomainManager.disable(account: account)
        case .refresh: try await DomainManager.refresh(account: account)
        case .prune: try await DomainManager.prune(account: account, maxAgeHours: FinderCacheRetention.validated(request.maxAgeHours), reserveGiB: CacheDiskPressure.validated(request.reserveGiB))
        case .diskUsage: response.diskUsage = try await DomainManager.diskUsage(account: account)
        case .activity: response.activity = try await DomainManager.activity(account: account)
        case .reviewPriorChanges:
            guard let ids = request.transferIDs, ids.count <= 600 else { throw CloudFailure(tr("无效的历史记录范围。")) }
            let data = try JSONEncoder().encode(ids)
            response.pendingReview = try await DomainManager.providerResponse(account: account, timeout: 16) { proxy, reply in
                proxy.reviewPriorChanges(request: data, reply: reply)
            }
        case .verificationTarget:
            guard let ticket = request.transferID else { throw CloudFailure(tr("缺少本次校验请求。")) }
            response.verificationTarget = try await DomainManager.providerResponse(account: account) { proxy, reply in
                proxy.verificationTarget(ticket: ticket.uuidString, reply: reply)
            }
        case .verifyUpload:
            guard let id = request.transferID else { throw CloudFailure(tr("缺少上传记录标识。")) }
            response.uploadCheck = try await DomainManager.checkUpload(account: account, id: id)
        case .conflictLocations:
            guard let id = request.transferID else { throw CloudFailure(tr("缺少同步问题记录标识。")) }
            response.conflictLocations = try await DomainManager.conflictLocations(account: account, id: id)
        case .inspectUploadCopies, .releaseUploadCopies:
            response.uploadCopies = try await DomainManager.uploadCopies(account: account, ids: request.transferIDs ?? [],
                release: request.operation == .releaseUploadCopies)
        case .cancelDownload:
            guard let id = request.transferID else { throw CloudFailure(tr("缺少下载任务标识。")) }
            try await DomainManager.cancelDownload(account: account, id: id)
        case .revealIssue, .retryIssue:
            guard let id = request.transferID else { throw CloudFailure(tr("缺少同步问题记录标识。")) }
            try await DomainManager.actOnIssue(account: account, id: id,
                retry: request.operation == .retryIssue, conflict: request.revealConflict == true)
        case .open:
            let state = try await DomainManager.state(account: account)
            guard let root = state.root,
                  let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                throw CloudFailure(tr("访达无法打开这个位置。"))
            }
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            _ = try await NSWorkspace.shared.open([root], withApplicationAt: finder, configuration: .init())
        }
        return response
    }

    static func main() async {
        let parent = getppid()
        guard authorizedParent() else { exit(77) }
        if CommandLine.arguments.dropFirst().first == BrokerStatusIO.argument {
            do { try await serveStatus(parent: parent) }
            catch BrokerStatusIO.Failure.timeout { return }
            catch BrokerStatusIO.Failure.lost { return }
            catch { exit(65) }
            return
        }
        let response: NativeBrokerReply
        do {
            let input = try FileHandle.standardInput.readToEnd() ?? Data()
            guard input.count <= 1_048_576 else { throw CloudFailure(tr("访达配置请求过长。")) }
            let request = try JSONDecoder().decode(NativeBrokerRequest.self, from: input)
            response = try await execute(request)
        } catch {
            response = NativeBrokerReply(error: error.localizedDescription)
        }
        if let data = try? JSONEncoder().encode(response) {
            _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }
}
