import FileProvider
import Foundation

extension ProtectedTrash {
    init(providerCredentials c: DAVAccessCredentials) {
        self.init(c) {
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
        if !readOnly { try await ProtectedTrash(providerCredentials: credentials).prune() }
    }

    func protectedTrash(request: Data, reply: @escaping (Data?, String?) -> Void) {
        Task {
            do {
                let input = try JSONDecoder().decode(FinderTrashRequest.self, from: request)
                let (c, readOnly) = try trashLogin()
                let trash = ProtectedTrash(providerCredentials: c)
                let index = NativeProviderIndex(account: c.connectionID)
                if input.action != .list && input.action != .rules {
                    guard !readOnly else { throw ProviderWriteError.readOnly }
                    guard let id = input.id else { throw ProtectedTrash.Failure.noEntry }
                    switch input.action {
                    case .restore:
                        let path = try await trash.restore(id)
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
                    case .list, .rules: break
                    }
                }
                let state = try await trash.snapshot(rulesOnly: input.action == .rules) {
                    try index.protectedFolderURL($0, endpoint: c.endpoint)
                }
                reply(try JSONEncoder().encode(state), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }
}
