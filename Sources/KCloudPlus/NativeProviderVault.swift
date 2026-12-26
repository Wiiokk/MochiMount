import Foundation

struct NativeProviderLogin: Codable, Equatable {
    let endpoint: URL
    let username: String
    let password: String
    let readOnly: Bool
}

enum NativeProviderVault {
    private static let service = "app.kcloudplus.provider.logins.v1"
    private static let lock = NSLock()
    private static var active: [String: NativeProviderLogin] = [:]

    static func read(domain: String) throws -> NativeProviderLogin {
        try lock.withLock {
            if let login = active[domain] { return login }
            guard let bytes = try QuietKeychain.current(service: service, account: domain) else { throw CocoaError(.fileNoSuchFile) }
            let login = try JSONDecoder().decode(NativeProviderLogin.self, from: bytes)
            active[domain] = login
            return login
        }
    }

    static func write(_ login: NativeProviderLogin, domain: String) throws {
        try lock.withLock {
            if active[domain] == login { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try QuietKeychain.save(try encoder.encode(login), label: tr("MochiMount · 访达位置授权"), service: service, account: domain)
            active[domain] = login
        }
    }

    static func remove(domain: String) throws {
        try lock.withLock {
            active.removeValue(forKey: domain)
            try QuietKeychain.remove(service: service, account: domain)
        }
    }
}
