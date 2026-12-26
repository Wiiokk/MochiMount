import FileProvider
import Network

private final class ExpiryNetworkCheck: @unchecked Sendable {
    private let path = NWPathMonitor()
    private let lock = NSLock()
    private var pending: CheckedContinuation<Bool, Never>?

    func affordable() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.withLock { pending = continuation }
            path.pathUpdateHandler = { [weak self] value in
                self?.finish(value.status == .satisfied && !value.isConstrained && !value.isExpensive)
            }
            path.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { self.finish(false) }
        }
    }

    private func finish(_ result: Bool) {
        let callback = lock.withLock {
            defer { pending = nil }
            return pending
        }
        if let callback { path.cancel(); callback.resume(returning: result) }
    }
}
import Foundation

extension ProtectedTrash {
    init(providerCredentials c: DAVAccessCredentials, deletionProgress: Progress? = nil) {
        self.init(c, deletionProgress: deletionProgress) {
            let login = try NativeProviderVault.read(domain: c.connectionID)
            guard login.endpoint == c.endpoint, login.username == c.username, login.password == c.password else {
                throw DAVProbeError.invalidCredentials
            }
            guard !login.readOnly else { throw ProviderWriteError.readOnly }
        }
    }
}

extension NativeProviderIndex {
    func protectedFolderURL(_ id: String, endpoint: URL) throws -> URL? {
        do { return try url(for: .init(id), endpoint: endpoint) }
        catch let e as NSError where e.domain == NSFileProviderErrorDomain && e.code == NSFileProviderError.noSuchItem.rawValue {
            return nil
        }
    }
}

extension ProviderService {
    private func trashLogin() throws -> (DAVAccessCredentials, Bool) {
        let key = domain.identifier.rawValue
        let login = try NativeProviderVault.read(domain: key)
        return (.init(endpoint: login.endpoint, username: login.username, password: login.password, connectionID: key), login.readOnly)
    }

    func expireTrash() async throws {
        let (credentials, readOnly) = try trashLogin()
        if !readOnly, await ExpiryNetworkCheck().affordable() {
            try await ProtectedTrash(providerCredentials: credentials).prune()
        }
    }

    func protectedTrash(request: Data, reply: @escaping (Data?, String?) -> Void) {
        Task {
            do {
                let input = try JSONDecoder().decode(FinderTrashRequest.self, from: request)
                let (c, readOnly) = try trashLogin()
                let trash = ProtectedTrash(providerCredentials: c)
                let index = NativeProviderIndex(account: c.connectionID)
                var response = FinderTrashSnapshot(folders: [], items: [])
                var destination: [String]?
                switch input.action {
                case .checkHold:
                    response.safetyHold = try trash.currentHold()
                    reply(try JSONEncoder().encode(response), nil)
                    return
                case .progress:
                    response.progress = trash.recentProgress()
                    reply(try JSONEncoder().encode(response), nil)
                    return
                case .preview:
                    guard let id = input.id else { throw ProtectedTrash.Failure.noEntry }
                    let (url, digest) = try await trash.preview(id)
                    response.previewURL = url
                    response.previewDigest = digest
                    reply(try JSONEncoder().encode(response), nil)
                    return
                case .exportJournal:
                    response.journal = try await trash.exportJournal()
                    reply(try JSONEncoder().encode(response), nil)
                    return
                case .summary, .rules, .list: break
                case .checkOverwrite:
                    guard !readOnly, let original = input.original else { throw ProviderWriteError.readOnly }
                    try trash.guardUserPath(original)
                    if input.zeroReplacement == true { try trash.checkRisk(.empty, url: original) }
                    try trash.checkRisk(.overwrite, url: original)
                    reply(try JSONEncoder().encode(response), nil)
                    return
                case .pauseWrites:
                    guard !readOnly else { throw ProviderWriteError.readOnly }
                    try trash.checkRisk(.pause, url: c.endpoint)
                case .importJournal:
                    guard !readOnly, let data = input.journal else { throw ProviderWriteError.readOnly }
                    try await trash.importJournal(data)
                case .importRules:
                    guard !readOnly, let folders = input.importedFolders else { throw ProviderWriteError.readOnly }
                    try await trash.importRules(folders)
                case .archiveVersion:
                    guard !readOnly, let original = input.original, let parked = input.parked, let digest = input.proof else {
                        throw ProviderWriteError.readOnly
                    }
                    response.archivedVersion = try await trash.archiveVersion(original: original, parked: parked, proof: digest) {
                        try index.protectedFolderURL($0, endpoint: c.endpoint)
                    }
                    reply(try JSONEncoder().encode(response), nil)
                    return
                default:
                    guard !readOnly else { throw ProviderWriteError.readOnly }
                    guard let id = input.id else { throw ProtectedTrash.Failure.noEntry }
                    switch input.action {
                    case .resumeWrites: try trash.resumeWrites(id, allowOnce: input.allowOnce == true)
                    case .lockVersion, .unlockVersion: try await trash.lockVersion(id, locked: input.action == .lockVersion)
                    case .restore:
                        let path = try await trash.restore(id, parent: input.parent, rename: input.rename == true)
                        destination = path
                        if let manager = NSFileProviderManager(for: domain) {
                            let parentPath = Array(path.dropLast())
                            let known = try? index.known(endpoint: c.endpoint)
                            let parent = known?.first { (try? ProtectedTrash.path($0.2.url, under: c.endpoint)) == parentPath }?.0
                            for scope in Set([parent ?? .rootContainer, .workingSet]) {
                                try? await manager.signalEnumerator(for: scope)
                            }
                        }
                    case .unprotect: try await trash.unprotect(id)
                    case .enableVerification, .disableVerification:
                        try await trash.setVerification(id, enabled: input.action == .enableVerification)
                    case .configureHistory: try await trash.setHistory(id, policy: input.history)
                    case .extend: try await trash.extend(id)
                    default: throw ProtectedTrash.Failure.noEntry
                    }
                }
                var state = try await trash.snapshot(rulesOnly: input.action == .rules, summary: input.action != .list) {
                    try index.protectedFolderURL($0, endpoint: c.endpoint)
                }
                state.restoredPath = destination
                reply(try JSONEncoder().encode(state), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }
}
