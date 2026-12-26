import Foundation
import Security

enum MissingAppPassword: LocalizedError {
    case missing
    var errorDescription: String? { tr("请到连接管理输入此账号的 123 应用密码。") }
}

enum ReconnectReason {
    static func recognizes(_ error: Error) -> Bool {
        switch error {
        case is MissingAppPassword, DAVProbeError.invalidCredentials, DAVProbeError.http(401): return true
        default:
            let ns = error as NSError
            return ns.domain == NSOSStatusErrorDomain &&
                [errSecInteractionNotAllowed, errSecAuthFailed, errSecItemNotFound].map(Int.init).contains(ns.code)
        }
    }
}

enum CredentialStore {
    private static let service = "app.kcloudplus.desktop.webdav"

    static func read(_ id: String) throws -> String {
        guard let data = try QuietKeychain.current(service: service, account: id),
              let value = String(data: data, encoding: .utf8) else {
            throw MissingAppPassword.missing
        }
        return value
    }

    static func write(_ password: String, id: String) throws {
        try QuietKeychain.save(Data(password.utf8), label: tr("MochiMount · WebDAV 应用密码"), service: service, account: id)
    }

    static func remove(_ id: String) throws { try QuietKeychain.remove(service: service, account: id) }
}
