import Foundation

/// The official user/info response labels permanent and temporary space separately.
struct OpenCapacity: Equatable, Sendable {
    let used: Int64?
    let permanent: Int64?
    let temporary: Int64?

    static func fetch(token: String, webDAVAccount: String, endpoint: URL) async throws -> OpenCapacity {
        let request = try buildRequest(token: token, endpoint: endpoint)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 22
        let session = URLSession(configuration: config, delegate: OpenCapacityRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw CapacityError.invalidResponse }
            switch http.statusCode {
            case 200: break
            case 300..<400: throw CapacityError.redirect
            case 401, 403: throw CapacityError.unauthorized
            default: throw CapacityError.http(http.statusCode)
            }
            let limit = 128 * 1024
            guard response.expectedContentLength <= limit else { throw CapacityError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw CapacityError.invalidResponse }
                data.append(byte)
            }
            return try parse(data, webDAVAccount: webDAVAccount, endpoint: endpoint)
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw DAVProbeError.network(error.errorCode)
        }
    }

    static func canQuery(endpoint: URL) -> Bool {
        Pan123WebDAV.recognizes(endpoint)
    }

    static func buildRequest(token: String, endpoint: URL) throws -> URLRequest {
        guard canQuery(endpoint: endpoint) else { throw CapacityError.otherProvider }
        var secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.lowercased().hasPrefix("bearer ") { secret = String(secret.dropFirst(7)) }
        guard !secret.isEmpty, secret.utf8.count <= 16_384,
              secret.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CapacityError.invalidToken }
        let address = URL(string: "https://open-api.123pan.com/api/v1/user/info")!
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
        request.setValue("open_platform", forHTTPHeaderField: "Platform")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    static func parse(_ bytes: Data, webDAVAccount: String, endpoint: URL) throws -> OpenCapacity {
        guard canQuery(endpoint: endpoint) else { throw CapacityError.otherProvider }
        struct Status: Decodable { let code: Int }
        struct User: Decodable {
            let uid: Int64?
            let passport: String?
            let mail: String?
            let spaceUsed: Int64?
            let spacePermanent: Int64?
            let spaceTemp: Int64?
        }
        struct Response: Decodable { let data: User }
        let decoder = JSONDecoder()
        guard let status = try? decoder.decode(Status.self, from: bytes) else { throw CapacityError.invalidResponse }
        guard status.code == 0 else { throw CapacityError.service(status.code) }
        guard let user = try? decoder.decode(Response.self, from: bytes).data else { throw CapacityError.invalidResponse }

        let account = webDAVAccount.trimmingCharacters(in: .whitespacesAndNewlines)
        let officialUID = endpoint.host.flatMap { Pan123WebDAV.legacyUID($0.lowercased()) }
        if let officialUID, let returned = user.uid, String(returned) != officialUID { throw CapacityError.accountMismatch }
        let phone = normalizedPhone(account)
        let matchPhone = phone != nil && phone == user.passport.flatMap(normalizedPhone)
        let mail = account.lowercased()
        let matchMail = mail.contains("@") && !mail.contains("*") && mail == user.mail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A numeric login is not sufficient evidence of a UID on the shared server. Only use UID when
        // it also appears in the official legacy endpoint and equals the account actually configured.
        let matchUID = officialUID != nil && officialUID == account && user.uid.map(String.init) == officialUID
        guard matchPhone || matchMail || matchUID else { throw CapacityError.accountMismatch }
        let fields = [user.spaceUsed, user.spacePermanent, user.spaceTemp]
        guard fields.contains(where: { $0 != nil }), fields.compactMap({ $0 }).allSatisfy({ $0 >= 0 }) else {
            throw CapacityError.invalidResponse
        }
        return OpenCapacity(used: user.spaceUsed, permanent: user.spacePermanent, temporary: user.spaceTemp)
    }

    private static func normalizedPhone(_ value: String) -> String? {
        var digits = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if digits.hasPrefix("+86") && digits.utf8.count == 14 { digits.removeFirst(3) }
        else if digits.hasPrefix("0086") && digits.utf8.count == 15 { digits.removeFirst(4) }
        guard (6...15).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return digits
    }

    enum CapacityError: LocalizedError, Equatable {
        case otherProvider, invalidToken, unauthorized, redirect, invalidResponse, accountMismatch, http(Int), service(Int)

        var errorDescription: String? {
            switch self {
            case .otherProvider: return tr("此项查询仅适用于 123 云盘官方 WebDAV 地址。")
            case .invalidToken: return tr("请输入有效的开放平台 access token。")
            case .unauthorized: return tr("开放平台拒绝访问，请核对独立 access token 是否有效以及应用授权。")
            case .redirect: return tr("容量接口请求发生重定向，查询已停止。")
            case .invalidResponse: return tr("开放平台未返回可识别的账号容量数据。")
            case .accountMismatch: return tr("无法确认开放平台账号与当前 WebDAV 账号相同，容量未载入。")
            case .http(let code): return tr("开放平台请求失败（HTTP \(code)）。")
            case .service(let code): return tr("开放平台未完成查询（业务代码 \(code)）。请核对 token 及其授权。")
            }
        }
    }
}

private final class OpenCapacityRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
