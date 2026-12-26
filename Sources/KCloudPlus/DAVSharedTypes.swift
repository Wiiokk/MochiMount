import Foundation

struct DAVAccessCredentials: Sendable {
    let endpoint: URL
    let username: String
    let password: String
    let connectionID: String
}

enum FileCacheError: LocalizedError, Equatable {
    case missing, notFile, wrongLength, remoteChanged, locallyEdited, unsafe, unavailable

    var errorDescription: String? {
        switch self {
        case .missing: return tr("本机没有可用的缓存副本。")
        case .notFile: return tr("请选择一个普通云端文件。")
        case .wrongLength: return tr("下载内容与服务端报告的字节数不一致，原缓存已保留。")
        case .remoteChanged: return tr("下载期间云端文件已更改，请刷新后重试。")
        case .locallyEdited: return tr("检测到本地副本已被修改，文件已保留。请在离线列表中打开或移走该副本，再更新或释放缓存。")
        case .unsafe: return tr("缓存目录结构或索引异常，已有文件已保留。")
        case .unavailable: return tr("无法访问本机缓存。请检查磁盘空间及目录权限。")
        }
    }
}
