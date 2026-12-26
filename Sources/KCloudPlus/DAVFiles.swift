import Foundation

struct DAVEntry: Identifiable, Hashable, Codable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64?
    let createdAt: Date?
    let modifiedAt: Date?
    let etag: String?
    /// Local only. The provider keeps its stable identifier when a missing
    /// directory returns, but old Finder mutations must not follow that ID.
    /// Missing on legacy entries and never part of the DAV resource identity.
    var directoryGeneration: UUID? = nil
    var id: URL { url }

    static func == (lhs: DAVEntry, rhs: DAVEntry) -> Bool {
        lhs.url == rhs.url && lhs.name == rhs.name && lhs.isDirectory == rhs.isDirectory &&
        lhs.size == rhs.size && lhs.createdAt == rhs.createdAt &&
        lhs.modifiedAt == rhs.modifiedAt && lhs.etag == rhs.etag
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(name)
        hasher.combine(isDirectory)
        hasher.combine(size)
        hasher.combine(createdAt)
        hasher.combine(modifiedAt)
        hasher.combine(etag)
    }
}

extension UploadConfirmation {
    init?(_ final: DAVEntry, at now: Date = Date()) {
        guard let size = final.size, size >= 0, !final.isDirectory else { return nil }
        self.init(name: final.name, bytes: size, confirmedAt: now, etag: final.etag, modifiedAt: final.modifiedAt)
    }
}

extension UploadCloudCheck {
    static func compare(_ entry: DAVEntry?, expectedBytes: Int64, initial: UploadConfirmation?,
                        at now: Date = Date()) -> Self {
        let result: Result
        if let entry {
            if entry.isDirectory { result = .changed }
            else if let size = entry.size {
                if size != expectedBytes { result = .changed }
                else if let initial, let previous = initial.etag, !previous.isEmpty,
                        let current = entry.etag, !current.isEmpty {
                    // 123 may briefly present the same validator with a weak prefix.
                    func normalized(_ tag: String) -> String { tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag }
                    result = normalized(previous) == normalized(current) ? .matched : .changed
                } else if let initial, let previous = initial.modifiedAt, let current = entry.modifiedAt {
                    result = previous == current ? .matched : .changed
                } else { result = .sizeOnly }
            } else { result = .unavailable }
        } else { result = .missing }
        return Self(result: result, checkedAt: now, name: entry?.name)
    }
}

struct DAVQuota: Equatable, Sendable {
    let used: Int64?
    let available: Int64?

    var total: Int64? {
        guard let used, let available else { return nil }
        let sum = used.addingReportingOverflow(available)
        return sum.overflow ? nil : sum.partialValue
    }
}

enum DAVFileError: LocalizedError, Equatable {
    case invalidPath, invalidName, malformed, oversized, exists, stale, locked, denied, partialDelete, pendingDelete
    case unsupported(String), unexpected(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPath: return tr("地址不在当前授权目录内，或包含无法安全解析的路径。")
        case .invalidName: return tr("请输入一个有效名称，不能使用斜线、控制字符、单独的点或双点。")
        case .malformed: return tr("服务器返回的目录元数据不完整或格式不正确。")
        case .oversized: return tr("目录元数据超过单次读取上限。请使用更小的授权目录，或在访达中打开。")
        case .exists: return tr("同名项目已存在，请更换名称。")
        case .stale: return tr("项目已被更改，请刷新目录后重试。")
        case .locked: return tr("该项目已被锁定，请结束正在进行的操作后重试。")
        case .denied: return tr("服务端拒绝本次写入。请核对授权文件夹及其读写权限。")
        case .partialDelete: return tr("服务端报告部分删除未完成，请刷新目录检查结果。")
        case .pendingDelete: return tr("删除结果尚未确认。请稍后刷新目录，避免重复删除。")
        case .unsupported(let method): return tr("此 WebDAV 服务或代理未允许 \(method) 操作。")
        case .unexpected(let code): return tr("WebDAV 服务返回了非预期的 HTTP \(code)。")
        }
    }
}

/// All resource addresses stay within the account's configured DAV collection.
enum DAVFiles {
    static func list(endpoint: URL, username: String, password: String, directory: URL, timeout: TimeInterval = 90, requireComplete: Bool = false) async throws -> [DAVEntry] {
        let response = try await perform("PROPFIND", endpoint: endpoint, target: directory, username: username, password: password,
            headers: ["Depth": "1"], body: properties(["resourcetype", "getcontentlength", "creationdate", "getlastmodified", "getetag"]), timeout: timeout)
        return try parseListing(response.body, directory: response.url, endpoint: endpoint, requireComplete: requireComplete)
    }

    static func quota(endpoint: URL, username: String, password: String) async throws -> DAVQuota {
        let response = try await perform("PROPFIND", endpoint: endpoint, target: endpoint, username: username, password: password,
            headers: ["Depth": "0"], body: properties(["quota-used-bytes", "quota-available-bytes"]))
        return try parseQuota(response.body, directory: response.url, endpoint: endpoint)
    }

    static func createFolder(endpoint: URL, username: String, password: String, directory: URL, name: String) async throws {
        let target = try safeChildURL(endpoint: endpoint, directory: directory, name: name)
        _ = try await perform("MKCOL", endpoint: endpoint, target: target, username: username, password: password, headers: ["If-None-Match": "*"])
    }

    static func delete(endpoint: URL, username: String, password: String, entry: DAVEntry) async throws {
        try validateTarget(entry.url, under: endpoint)
        guard try pathComponents(entry.url).count > pathComponents(endpoint).count else { throw DAVFileError.invalidPath }
        var headers: [String: String] = [:]
        if let etag = entry.etag, isStrongETag(etag) { headers["If-Match"] = etag }
        do {
            _ = try await perform("DELETE", endpoint: endpoint, target: entry.url, username: username, password: password, headers: headers)
        } catch DAVProbeError.network {
            // A disconnected client cannot tell whether the server committed the DELETE.
            throw DAVFileError.pendingDelete
        } catch DAVProbeError.http(let code) where code == 408 || code == 502 || code == 504 {
            throw DAVFileError.pendingDelete
        }
        // A successful DELETE can precede the disappearance of cached metadata at 123. Only observe
        // the resource after this point. A different writer may have reused its name in the meantime.
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        do {
            for delay in [0, 500, 1000, 1500] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0.15 else { break }
                guard let current = try await metadata(at: entry.url, endpoint: endpoint, username: username, password: password, timeout: min(2, remaining)) else { return }
                if let old = entry.etag, let now = current.etag, old != now { break }
            }
        } catch { throw DAVFileError.pendingDelete }
        throw DAVFileError.pendingDelete
    }

    static func metadata(at target: URL, credentials: DAVAccessCredentials, timeout: TimeInterval = 90) async throws -> DAVEntry? {
        try await metadata(at: target, endpoint: credentials.endpoint, username: credentials.username, password: credentials.password, timeout: timeout)
    }

    private static func metadata(at target: URL, endpoint: URL, username: String, password: String, timeout: TimeInterval = 90) async throws -> DAVEntry? {
        do {
            let request = try await perform("PROPFIND", endpoint: endpoint, target: target, username: username, password: password,
                headers: ["Depth": "0"], body: properties(["resourcetype", "getcontentlength", "creationdate", "getlastmodified", "getetag"]), timeout: timeout)
            let requested = try pathComponents(target)
            for response in try responses(request.body) {
                guard let url = resourceURL(response, directory: request.url, endpoint: endpoint),
                      try pathComponents(url) == requested else { continue }
                return try entry(url: url, name: requested.last ?? "/", properties: successfulProperties(response), dates: DAVDates())
            }
            throw DAVFileError.malformed
        } catch let DAVProbeError.http(code) where [404, 410].contains(code) {
            return nil
        }
    }

    static func moveWithoutReplacing(_ source: URL, to target: URL, credentials: DAVAccessCredentials) async throws {
        try validateTarget(source, under: credentials.endpoint)
        try validateTarget(target, under: credentials.endpoint)
        guard try pathComponents(source).count > pathComponents(credentials.endpoint).count,
              try pathComponents(source).dropLast() == pathComponents(target).dropLast(),
              try pathComponents(source) != pathComponents(target) else { throw DAVFileError.invalidPath }
        do {
            _ = try await perform("MOVE", endpoint: credentials.endpoint, target: source, username: credentials.username, password: credentials.password,
                headers: ["Destination": target.absoluteString, "Overwrite": "F"])
        } catch DAVFileError.stale { throw DAVFileError.exists }
    }

    /// MOVE for Finder renames and same-domain reparenting. Never replaces an existing destination.
    static func move(_ source: DAVEntry, to target: URL, credentials: DAVAccessCredentials) async throws {
        try validateTarget(source.url, under: credentials.endpoint)
        try validateTarget(target, under: credentials.endpoint)
        let base = try pathComponents(credentials.endpoint)
        let from = try pathComponents(source.url)
        let to = try pathComponents(target)
        guard from.count > base.count, to.count > base.count, from != to,
              !(source.isDirectory && to.starts(with: from)), let leaf = to.last else { throw DAVFileError.invalidPath }
        try Pan123WebDAV.validateNewName(leaf, on: credentials.endpoint)
        var headers = ["Destination": target.absoluteString, "Overwrite": "F"]
        if let tag = source.etag, isStrongETag(tag) { headers["If-Match"] = tag }
        _ = try await perform("MOVE", endpoint: credentials.endpoint, target: source.url, username: credentials.username,
                              password: credentials.password, headers: headers)
    }

    static func safeChildURL(endpoint: URL, directory: URL, name: String) throws -> URL {
        try validateTarget(directory, under: endpoint)
        try Pan123WebDAV.validateNewName(name, on: endpoint)
        guard validName(name), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DAVFileError.invalidName }
        guard var parts = URLComponents(url: directory, resolvingAgainstBaseURL: true),
              let segment = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) else {
            throw DAVFileError.invalidName
        }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        parts.percentEncodedPath += segment
        guard let target = parts.url else { throw DAVFileError.invalidPath }
        try validateTarget(target, under: endpoint)
        return target
    }

    static func validateTarget(_ target: URL, under endpoint: URL) throws {
        _ = try relativeComponents(of: target, under: endpoint)
    }

    static func relativeComponents(of target: URL, under endpoint: URL) throws -> ArraySlice<String> {
        try DAVProbe.validateEndpoint(endpoint)
        guard DAVProbe.permittedRedirect(from: endpoint, to: target) else { throw DAVFileError.invalidPath }
        let parent = try pathComponents(endpoint), child = try pathComponents(target)
        guard child.starts(with: parent) else { throw DAVFileError.invalidPath }
        return child.dropFirst(parent.count)
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func pathComponents(_ url: URL) throws -> [String] {
        guard let address = URLComponents(url: url, resolvingAgainstBaseURL: true) else { throw DAVFileError.invalidPath }
        let path = address.percentEncodedPath
        guard !path.contains("//") else { throw DAVFileError.invalidPath }
        return try path.split(separator: "/").map { part in
            guard let name = String(part).removingPercentEncoding, validName(name) else { throw DAVFileError.invalidPath }
            return name
        }
    }

    static func isStrongETag(_ value: String) -> Bool {
        // RFC 9110 entity tags have a quoted opaque value; weak validators cannot satisfy If-Match.
        let bytes = Array(value.utf8)
        return bytes.count >= 2 && bytes.first == 34 && bytes.last == 34
            && bytes.dropFirst().dropLast().allSatisfy { $0 == 0x21 || (0x23...0x7e).contains($0) || $0 >= 0x80 }
    }

    private static func properties(_ names: [String]) -> Data {
        Data(("""
            <?xml version="1.0" encoding="utf-8"?>
            <d:propfind xmlns:d="DAV:"><d:prop>
            """ + names.map { "<d:\($0)/>" }.joined() + "</d:prop></d:propfind>").utf8)
    }

    private struct Reply {
        let body: Data
        let url: URL
    }

    private static func perform(_ method: String, endpoint: URL, target: URL, username: String, password: String,
                                headers: [String: String], body: Data? = nil, timeout: TimeInterval = 90) async throws -> Reply {
        try validateTarget(target, under: endpoint)
        guard !username.isEmpty, !username.contains(":"), !password.isEmpty else { throw DAVProbeError.invalidCredentials }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = min(40, timeout)
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: DAVFilesRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        var address = target
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        do {
            for _ in 0..<5 {
                try Task.checkCancellation()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw DAVProbeError.network(NSURLErrorTimedOut) }
                var request = URLRequest(url: address, timeoutInterval: min(40, remaining))
                request.httpMethod = method
                request.httpBody = body
                request.allHTTPHeaderFields = headers
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
                if body != nil { request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type") }
                let (bytes, response) = try await session.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse else { throw DAVFileError.malformed }
                let code = http.statusCode
                if [301, 302, 303, 307, 308].contains(code) {
                    guard method != "DELETE", code != 303 || method == "PROPFIND",
                          let location = http.value(forHTTPHeaderField: "Location"),
                          let next = URL(string: location, relativeTo: address)?.absoluteURL,
                          (try? validateTarget(next, under: endpoint)) != nil,
                          try pathComponents(next) == pathComponents(address) else { throw DAVProbeError.redirect }
                    address = next
                    continue
                }

                switch (method, code) {
                case ("PROPFIND", 207):
                    let limit = 32 * 1024 * 1024
                    guard response.expectedContentLength <= limit else { throw DAVFileError.oversized }
                    var data = Data()
                    for try await byte in bytes {
                        guard data.count < limit else { throw DAVFileError.oversized }
                        data.append(byte)
                    }
                    return Reply(body: data, url: address)
                case ("MKCOL", 201), ("DELETE", 200), ("DELETE", 202), ("DELETE", 204), ("MOVE", 201), ("MOVE", 204):
                    return Reply(body: Data(), url: address)
                case ("MKCOL", 405), ("MKCOL", 412): throw DAVFileError.exists
                case ("DELETE", 207): throw DAVFileError.partialDelete
                case (_, 412): throw DAVFileError.stale
                case (_, 423): throw DAVFileError.locked
                case (_, 403) where method != "PROPFIND": throw DAVFileError.denied
                case (_, 405), (_, 501): throw DAVFileError.unsupported(method)
                case (_, 200..<300): throw DAVFileError.unexpected(code)
                default: throw DAVProbeError.http(code)
                }
            }
            throw DAVProbeError.tooManyRedirects
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw DAVProbeError.network(error.errorCode)
        }
    }

    private static func responses(_ data: Data, requireComplete: Bool = false) throws -> [XMLElement] {
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              document.dtd == nil, let root = document.rootElement(), root.localName == "multistatus", root.uri == "DAV:" else {
            throw DAVFileError.malformed
        }
        if requireComplete {
            // An unknown or nested result must never turn an incomplete listing into an empty directory.
            for case let node as XMLElement in root.children ?? [] {
                guard node.uri == "DAV:", node.localName == "response" || node.localName == "responsedescription" else {
                    throw DAVFileError.malformed
                }
            }
        }
        return root.elements(forLocalName: "response", uri: "DAV:")
    }

    private static func statusCode(_ node: XMLElement) -> Int? {
        guard let text = node.elements(forLocalName: "status", uri: "DAV:").first?.stringValue else { return nil }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/") else { return nil }
        return Int(parts[1])
    }

    private static func successfulProperties(_ response: XMLElement) throws -> [String: XMLElement] {
        if let code = statusCode(response), !(200..<300).contains(code) { throw DAVProbeError.http(code) }
        var result: [String: XMLElement] = [:]
        for stat in response.elements(forLocalName: "propstat", uri: "DAV:") {
            guard let code = statusCode(stat), (200..<300).contains(code),
                  let props = stat.elements(forLocalName: "prop", uri: "DAV:").first else { continue }
            for case let item as XMLElement in props.children ?? [] {
                if item.uri == "DAV:", let key = item.localName { result[key] = item }
            }
        }
        return result
    }

    private static func resourceURL(_ element: XMLElement, directory: URL, endpoint: URL) -> URL? {
        guard let href = element.elements(forLocalName: "href", uri: "DAV:").first?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty,
              var parts = URLComponents(url: directory, resolvingAgainstBaseURL: true) else { return nil }
        // A few servers return relative member names. Resolve them against the collection even when its request URL lacks a slash.
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        guard let base = parts.url, let resource = URL(string: href, relativeTo: base)?.absoluteURL,
              (try? validateTarget(resource, under: endpoint)) != nil else { return nil }
        return resource
    }

    private static func byteCount(_ property: XMLElement?) -> Int64? {
        guard let text = property?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let value = Int64(text), value >= 0 else { return nil }
        return value
    }

    static func parseQuota(_ data: Data, directory: URL, endpoint: URL) throws -> DAVQuota {
        let current = try pathComponents(directory)
        for response in try responses(data) {
            guard let url = resourceURL(response, directory: directory, endpoint: endpoint),
                  try pathComponents(url) == current else { continue }
            let props = try successfulProperties(response)
            return DAVQuota(used: byteCount(props["quota-used-bytes"]), available: byteCount(props["quota-available-bytes"]))
        }
        throw DAVFileError.malformed
    }

    private static func entry(url: URL, name: String, properties: [String: XMLElement], dates: DAVDates) throws -> DAVEntry {
        guard let type = properties["resourcetype"] else { throw DAVFileError.malformed }
        let folder = !type.elements(forLocalName: "collection", uri: "DAV:").isEmpty
        return DAVEntry(url: url, name: name, isDirectory: folder, size: folder ? nil : byteCount(properties["getcontentlength"]),
            createdAt: dates.parse(properties["creationdate"]?.stringValue), modifiedAt: dates.parse(properties["getlastmodified"]?.stringValue),
            etag: properties["getetag"]?.stringValue)
    }

    static func parseListing(_ data: Data, directory: URL, endpoint: URL, requireComplete: Bool = false) throws -> [DAVEntry] {
        let current = try pathComponents(directory)
        let dates = DAVDates()
        var entries: [DAVEntry] = []
        var seen = Set<String>()
        var foundCollection = false
        for response in try responses(data, requireComplete: requireComplete) {
            if requireComplete {
                let statuses = response.elements(forLocalName: "status", uri: "DAV:")
                guard response.elements(forLocalName: "href", uri: "DAV:").count == 1,
                      statuses.isEmpty || (statuses.count == 1 && statusCode(response) != nil),
                      response.elements(forLocalName: "error", uri: "DAV:").isEmpty,
                      response.elements(forLocalName: "response", uri: "DAV:").isEmpty else {
                    throw DAVFileError.malformed
                }
            }
            guard let url = resourceURL(response, directory: directory, endpoint: endpoint) else {
                if requireComplete { throw DAVFileError.malformed }
                continue
            }
            let parts = try pathComponents(url)
            let isSelf = parts == current
            guard isSelf || (parts.count == current.count + 1 && parts.starts(with: current)) else {
                if requireComplete { throw DAVFileError.malformed }
                continue
            }
            if !requireComplete, !isSelf, let code = statusCode(response), [403, 404, 410].contains(code) { continue }
            let item = try entry(url: url, name: parts.last ?? "/", properties: successfulProperties(response), dates: dates)
            if isSelf {
                guard item.isDirectory else { throw DAVProbeError.notDirectory }
                if requireComplete && foundCollection { throw DAVFileError.malformed }
                foundCollection = true
                continue
            }
            if seen.insert(item.name).inserted { entries.append(item) }
            else if requireComplete { throw DAVFileError.malformed }
        }
        guard foundCollection else { throw DAVFileError.malformed }
        return entries
    }
}

private final class DAVFilesRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct DAVDates {
    let http: DateFormatter
    let iso = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()

    init() {
        http = DateFormatter()
        http.locale = Locale(identifier: "en_US_POSIX")
        http.calendar = Calendar(identifier: .gregorian)
        http.timeZone = TimeZone(secondsFromGMT: 0)
        http.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        http.isLenient = false
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func parse(_ value: String?) -> Date? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !text.hasPrefix("0001-"), !text.contains(" 0001 ") else { return nil }
        return iso.date(from: text) ?? fractional.date(from: text) ?? http.date(from: text)
    }
}
