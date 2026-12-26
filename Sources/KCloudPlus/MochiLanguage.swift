import Foundation

/// Localize only app-owned templates. Filenames, WebDAV paths and passwords
/// never become format strings or lookup keys. Slots may move across languages.
struct MochiMessage: ExpressibleByStringLiteral, ExpressibleByStringInterpolation {
    let key: String
    let arguments: [String]

    init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    init(stringInterpolation interpolation: StringInterpolation) {
        key = interpolation.key
        arguments = interpolation.values
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var values = [String]()
        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            values.reserveCapacity(interpolationCount)
        }
        mutating func appendLiteral(_ literal: String) { key += literal }
        mutating func appendInterpolation<T>(_ value: T) {
            key += "{\(values.count)}"
            values.append(String(describing: value))
        }
    }

    func render(_ template: String) -> String {
        guard !arguments.isEmpty else { return template }
        // One pass: a literal "{1}" in the name of a file remains "{1}".
        var result = ""
        var rest = template[...]
        while let begin = rest.firstIndex(of: "{"), let end = rest[begin...].firstIndex(of: "}") {
            let slot = rest.index(after: begin)..<end
            result += rest[..<begin]
            if let index = Int(rest[slot]), arguments.indices.contains(index) {
                result += arguments[index]
            } else {
                result += rest[begin...end]
            }
            rest = rest[rest.index(after: end)...]
        }
        result += rest
        return result
    }
}

enum MochiLanguage {
    static let supported = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es", "pt-BR"]

    // Each target ships its own resources. A command-line test harness without
    // a bundle deliberately gets the source strings used by its fixtures.
    static func label(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }

    // The original provider wrote this exact rejection into its journal. Keep
    // the wire value stable when the user changes language between sessions.
    static let refused = "访达写入已暂停。请在 MochiMount 的“最近删除”中复核异常操作，原件仍保留。"
    static let inaccessibleKeychain = "钥匙串当前不允许此版本读取授权。请在连接管理中重新输入 123 应用密码；若登录钥匙串已锁定，可先自行解锁。"
    static func journalMessage(_ value: String) -> String {
        for key in [refused, inaccessibleKeychain] where label(key) == value { return key }
        return value
    }
}

func tr(_ text: MochiMessage) -> String {
    let normal = MochiLanguage.label(text.key)
    guard text.arguments.first == "1" else { return text.render(normal) }
    // Only opt-in count templates provide a singular form. The lookup uses
    // the literal template, never the interpolated filename or other data.
    let singular = Bundle.main.localizedString(forKey: text.key + "#one", value: normal, table: nil)
    return text.render(singular)
}
