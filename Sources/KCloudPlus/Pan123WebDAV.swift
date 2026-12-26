import Foundation

enum Pan123WebDAV {
    static func recognizes(_ endpoint: URL) -> Bool {
        guard (try? DAVProbe.validateEndpoint(endpoint)) != nil, endpoint.scheme?.lowercased() == "https",
              (endpoint.port ?? 443) == 443, let host = endpoint.host?.lowercased(),
              endpoint.pathComponents.dropFirst().first == "webdav" else { return false }
        return host == "webdav.123pan.cn" || legacyUID(host) != nil
    }

    static func legacyUID(_ host: String) -> String? {
        let prefix = "webdav-", suffix = ".pd1.123pan.cn"
        guard host.hasPrefix(prefix), host.hasSuffix(suffix) else { return nil }
        let id = host.dropFirst(prefix.count).dropLast(suffix.count)
        return !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) } ? String(id) : nil
    }

    enum NameError: LocalizedError, Equatable {
        case forbidden(String), tooLong, allSpaces

        var errorDescription: String? {
            switch self {
            case .forbidden(let symbol): return tr("123 云盘的名称不能包含「\(symbol)」。请换成连字符或下划线。")
            case .tooLong: return tr("名称超过 255 个字符。请缩短名称，保留需要的文件扩展名。")
            case .allSpaces: return tr("123 云盘的名称不能全部为空格。请输入至少一个可见字符。")
            }
        }
    }

    // The provider's upload documentation agrees that names with 256 or more characters
    // and these ASCII characters are invalid. Existing hrefs must remain usable.
    static func validateNewName(_ name: String, on endpoint: URL) throws {
        guard recognizes(endpoint) else { return }
        let forbidden = CharacterSet(charactersIn: "\"" + "\\" + "/:*?|><")
        if let symbol = name.unicodeScalars.first(where: forbidden.contains) {
            throw NameError.forbidden(String(symbol))
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NameError.allSpaces }
        guard name.unicodeScalars.count <= 255 else { throw NameError.tooLong }
    }
}
