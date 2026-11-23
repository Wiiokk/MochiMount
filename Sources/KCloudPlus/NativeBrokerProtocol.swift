import Foundation

struct NativeBrokerRequest: Codable, Sendable {
    enum Operation: String, Codable, Sendable { case state, enable, configured, configure, disable, refresh, prune, activity, open }
    let operation: Operation
    let account: String
    var endpoint: URL?
    var username: String?
    var password: String?
    var readOnly = false
    var maxAgeHours: Int?
}

struct NativeBrokerReply: Codable, Sendable {
    var root: URL?
    var flag = false
    var activity: Data?
    var error: String?
}
