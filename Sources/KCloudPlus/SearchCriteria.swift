import Foundation

struct SearchCriteria {
    var terms: [String] = []
    private var types = Set<String>()
    private var minimum: Double?
    private var maximum: Double?
    private var since: Date?
    private var downloaded = false
    private var pinned = false
    private var pending = false

    init(_ text: String, now: Date = Date()) {
        for token in text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) {
            if token.hasPrefix("type:"), token.count > 5 {
                types.formUnion(token.dropFirst(5).split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
            } else if token.hasPrefix("size:>"), let n = Self.bytes(String(token.dropFirst(6))) { minimum = n }
            else if token.hasPrefix("size:<"), let n = Self.bytes(String(token.dropFirst(6))) { maximum = n }
            else if token.hasPrefix("最近"), token.hasSuffix("天"), let days = Int(token.dropFirst(2).dropLast()), (1...3650).contains(days) {
                since = now.addingTimeInterval(-Double(days) * 86400)
            } else if token == "已下载" { downloaded = true }
            else if token == "长期保留" || token == "已保留" { pinned = true }
            else if token == "待同步" || token == "待上传" { pending = true }
            else { terms.append(token) }
        }
    }
    private static func bytes(_ s: String) -> Double? {
        let number = s.prefix(while: { $0.isNumber || $0 == "." })
        guard let value = Double(number), value.isFinite, value >= 0 else { return nil }
        let unit = String(s.dropFirst(number.count))
        let units: [String: Double] = ["":1,"b":1,"kb":1e3,"mb":1e6,"gb":1e9,"tb":1e12,
                                       "kib":1024,"mib":1048576,"gib":1073741824]
        return units[unit].map { $0 * value }
    }
    func matches(_ entry: IndexHit) -> Bool {
        if !types.isEmpty && !types.contains((entry.name as NSString).pathExtension.lowercased()) { return false }
        if let minimum, entry.size.map({ Double($0) > minimum }) != true { return false }
        if let maximum, entry.size.map({ Double($0) < maximum }) != true { return false }
        if let since, entry.modified.map({ $0 >= since }) != true { return false }
        if downloaded && entry.downloaded != true || pinned && entry.held != true || pending && entry.pending != true { return false }
        return true
    }
}

struct SearchFavorite: Codable, Identifiable, Equatable {
    var id = UUID()
    let text: String
    let kind: Int
    let order: Int
    var label: String {
        ([text, [1:"文件夹",2:"文件",3:"≥100 MB",4:"已下载",5:"已保留",6:"待同步"][kind] ?? "",
          [1:"最近修改",2:"最大在前"][order] ?? ""]).filter { !$0.isEmpty }.joined(separator: " · ")
    }
    static func read(_ key: String) -> [Self] {
        guard let data = UserDefaults.standard.data(forKey: "Mochi.searchSaved." + key) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }
    static func store(_ rows: [Self], account: String) {
        if let data = try? JSONEncoder().encode(Array(rows.prefix(40))) {
            UserDefaults.standard.set(data, forKey: "Mochi.searchSaved." + account)
        }
    }
}
