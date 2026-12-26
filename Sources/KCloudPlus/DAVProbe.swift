import CFNetwork
import Foundation
import Security

struct DAVProbeResult: Sendable {
    let statusCode: Int
    let latencyMS: Int
}

enum DAVProbeError: LocalizedError, Equatable {
    case invalidEndpoint
    case insecureEndpoint
    case invalidCredentials
    case redirect
    case tooManyRedirects
    case unexpectedResponse
    case notDirectory
    case responseTooLarge
    case secureConnectionInterrupted
    case http(Int)
    case network(Int)

    /// CFNetwork can wrap a peer closing the stream without a TLS close
    /// notification in a generic secure-connection failure. Only this read-only
    /// probe examines the diagnostics. URLSession still evaluates trust.
    static func connectionFailure(_ error: URLError) -> Self {
        let fallback = Self.network(error.errorCode)
        guard error.code == .secureConnectionFailed else { return fallback }
        var current = error as NSError
        var observedClose = false
        // The optional stream diagnostics vary by OS release. Keep the security
        // warning when the chain is incomplete, unfamiliar or contradictory.
        for _ in 0..<4 {
            let info = current.userInfo
            guard info[NSURLErrorFailingURLPeerTrustErrorKey] == nil,
                  current.code == NSURLErrorSecureConnectionFailed,
                  current.domain == NSURLErrorDomain || current.domain == kCFErrorDomainCFNetwork as String
            else { return fallback }
            if info["_kCFStreamErrorDomainKey"] != nil || info["_kCFStreamErrorCodeKey"] != nil {
                guard info["_kCFStreamErrorDomainKey"] as? Int == Int(kCFStreamErrorDomainSSL),
                      info["_kCFStreamErrorCodeKey"] as? Int == Int(errSSLClosedNoNotify)
                else { return fallback }
                observedClose = true
            }
            if let original = info["_kCFNetworkCFStreamSSLErrorOriginalValue"],
               original as? Int != Int(errSSLClosedNoNotify) { return fallback }
            guard let next = info[NSUnderlyingErrorKey] else {
                return observedClose ? .secureConnectionInterrupted : fallback
            }
            guard let cause = next as? NSError else { return fallback }
            current = cause
        }
        return fallback
    }

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return tr("请输入完整的 WebDAV 服务器地址，地址中不能包含账号、密码、查询参数或片段。")
        case .insecureEndpoint:
            return tr("远程连接需要 HTTPS 才能安全传输应用密码。")
        case .invalidCredentials:
            return tr("请填写授权页显示的账号和应用密码，账号中不能包含冒号。")
        case .redirect:
            return tr("服务器要求跳转到其他站点、端口或协议。请从授权页复制最终的 HTTPS 挂载地址。")
        case .tooManyRedirects:
            return tr("服务器重定向过多。请确认授权页中的最终挂载地址。")
        case .unexpectedResponse:
            return tr("服务端没有返回有效的 WebDAV 目录信息。请检查挂载路径及代理配置。")
        case .notDirectory:
            return tr("此地址指向文件。请选择已授权的文件夹。")
        case .responseTooLarge:
            return tr("目录探测响应异常大。请检查地址指向的是否为 WebDAV 服务。")
        case .secureConnectionInterrupted:
            return tr("安全连接意外中断。请检查网络或代理设置。")
        case .http(401):
            return tr("认证失败（HTTP 401）。请核对授权页显示的账号和为 MochiMount 生成的应用密码。")
        case .http(403):
            return tr("访问被拒绝（HTTP 403）。请检查第三方挂载权益、授权文件夹和读取权限。")
        case .http(404):
            return tr("找不到挂载目录（HTTP 404）。请核对完整地址和授权文件夹。")
        case .http(405), .http(501):
            return tr("服务端不支持 PROPFIND。请确认该地址提供 WebDAV，并检查反向代理允许的方法。")
        case .http(407):
            return tr("网络代理要求认证（HTTP 407）。请检查 macOS 网络代理设置。")
        case .http(400):
            return tr("服务端拒绝了请求格式（HTTP 400）。请核对远端路径和名称。")
        case .http(408):
            return tr("服务端等待请求超时（HTTP 408）。请检查网络连接，再刷新目录确认结果。")
        case .http(409):
            return tr("当前目录状态与操作冲突（HTTP 409）。请刷新父目录，检查目录是否已移动以及目标名称是否被占用。")
        case .http(413):
            return tr("上传内容超过服务端或代理的单次请求大小限制（HTTP 413）。请核对账号的单文件额度及代理限制。")
        case .http(423):
            return tr("目标资源被锁定（HTTP 423）。请关闭占用该资源的编辑或传输任务后重试。")
        case .http(429):
            return tr("服务端正在限流（HTTP 429）。请先暂停其他传输，稍后再试。")
        case .http(500):
            return tr("服务端处理请求时出错（HTTP 500）。请先刷新目录，核对目标是否已存在。")
        case .http(502):
            return tr("网关收到上游服务的无效响应（HTTP 502）。请先刷新目录核对结果，服务恢复后再重试。")
        case .http(503):
            return tr("服务端暂时不可用（HTTP 503）。请稍后刷新目录确认服务恢复，再重试。")
        case .http(504):
            return tr("网关等待上游响应超时（HTTP 504）。请先刷新云端目录，核对文件名和大小，再决定是否重试。")
        case .http(507):
            return tr("服务端存储空间或配额不足（HTTP 507）。请检查云盘可用额度，释放空间或扩容后重试。")
        case .http(let code):
            return tr("WebDAV 服务返回 HTTP \(code)。")
        case .network(NSURLErrorTimedOut):
            return tr("连接超时。请检查网络和服务器地址后重试。")
        case .network(NSURLErrorCannotFindHost), .network(NSURLErrorDNSLookupFailed):
            return tr("无法解析服务器域名。请检查服务器地址及 DNS 设置。")
        case .network(NSURLErrorNotConnectedToInternet), .network(NSURLErrorNetworkConnectionLost):
            return tr("网络已断开，请恢复网络连接后重试。")
        case .network(NSURLErrorCannotConnectToHost):
            return tr("无法连接服务器。请检查网络、服务器端口和代理设置。")
        case .network(NSURLErrorSecureConnectionFailed), .network(NSURLErrorServerCertificateUntrusted),
             .network(NSURLErrorServerCertificateHasBadDate), .network(NSURLErrorServerCertificateHasUnknownRoot),
             .network(NSURLErrorServerCertificateNotYetValid):
            return tr("TLS 验证失败。请检查服务器证书、系统时间及网络代理。")
        case .network(let code):
            return tr("网络请求失败（错误 \(code)）。请检查网络及代理设置。")
        }
    }
}

enum DAVProbe {
    private static let maximumResponseBytes = 512 * 1024
    private static let requestBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/></D:prop></D:propfind>
        """.utf8)

    static func validateEndpoint(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let host = components.host?.lowercased(), !host.isEmpty,
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw DAVProbeError.invalidEndpoint
        }
        guard scheme == "https" || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) else {
            throw DAVProbeError.insecureEndpoint
        }
    }

    static func check(endpoint: URL, username: String, password: String, timeout: TimeInterval = 15) async throws -> DAVProbeResult {
        try validateEndpoint(endpoint)
        guard !username.isEmpty, !password.isEmpty, !username.contains(":") else {
            throw DAVProbeError.invalidCredentials
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let duration = timeout.isFinite ? max(1, min(timeout, 120)) : 15
        configuration.timeoutIntervalForResource = duration
        let session = URLSession(configuration: configuration, delegate: DAVSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let start = ProcessInfo.processInfo.systemUptime
        let authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        var target = endpoint
        do {
            for _ in 0..<5 {
                try Task.checkCancellation()
                let remaining = duration - (ProcessInfo.processInfo.systemUptime - start)
                guard remaining > 0 else { throw DAVProbeError.network(NSURLErrorTimedOut) }
                var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: remaining)
                request.httpMethod = "PROPFIND"
                request.httpBody = requestBody
                request.setValue("0", forHTTPHeaderField: "Depth")
                request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
                let (bytes, response) = try await session.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse else { throw DAVProbeError.unexpectedResponse }

                if [301, 302, 303, 307, 308].contains(http.statusCode) {
                    guard let location = http.value(forHTTPHeaderField: "Location"),
                          let next = URL(string: location, relativeTo: target)?.absoluteURL,
                          permittedRedirect(from: endpoint, to: next) else { throw DAVProbeError.redirect }
                    target = next
                    continue
                }

                guard http.statusCode == 207 else {
                    if (200..<300).contains(http.statusCode) { throw DAVProbeError.unexpectedResponse }
                    throw DAVProbeError.http(http.statusCode)
                }
                var data = Data()
                guard response.expectedContentLength <= Int64(maximumResponseBytes) else { throw DAVProbeError.responseTooLarge }
                for try await byte in bytes {
                    guard data.count < maximumResponseBytes else { throw DAVProbeError.responseTooLarge }
                    data.append(byte)
                }
                try validateCollection(data)
                return DAVProbeResult(statusCode: http.statusCode, latencyMS: Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded()))
            }
            throw DAVProbeError.tooManyRedirects
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw DAVProbeError.connectionFailure(error)
        }
    }

    static func permittedRedirect(from origin: URL, to next: URL) -> Bool {
        guard (try? validateEndpoint(next)) != nil else { return false }
        let defaultPort = origin.scheme?.lowercased() == "https" ? 443 : 80
        return origin.scheme?.lowercased() == next.scheme?.lowercased()
            && origin.host?.lowercased() == next.host?.lowercased()
            && (origin.port ?? defaultPort) == (next.port ?? defaultPort)
    }

    static func validateCollection(_ data: Data) throws {
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              document.dtd == nil, let root = document.rootElement(), root.uri == "DAV:", root.localName == "multistatus",
              let response = root.elements(forLocalName: "response", uri: "DAV:").first,
              let href = response.elements(forLocalName: "href", uri: "DAV:").first?.stringValue,
              !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DAVProbeError.unexpectedResponse
        }
        func status(_ element: XMLElement) -> Int? {
            guard let value = element.elements(forLocalName: "status", uri: "DAV:").first?.stringValue else { return nil }
            let parts = value.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/") else { return nil }
            return Int(parts[1])
        }
        if let code = status(response), !(200..<300).contains(code) { throw DAVProbeError.http(code) }
        for propstat in response.elements(forLocalName: "propstat", uri: "DAV:") {
            guard let prop = propstat.elements(forLocalName: "prop", uri: "DAV:").first,
                  let type = prop.elements(forLocalName: "resourcetype", uri: "DAV:").first,
                  let code = status(propstat) else { continue }
            guard (200..<300).contains(code) else { throw DAVProbeError.http(code) }
            guard !type.elements(forLocalName: "collection", uri: "DAV:").isEmpty else { throw DAVProbeError.notDirectory }
            return
        }
        throw DAVProbeError.unexpectedResponse
    }
}

private final class DAVSessionDelegate: NSObject, URLSessionTaskDelegate {
    // Evaluate redirects before rebuilding PROPFIND. URLSession can otherwise change the method and headers.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
