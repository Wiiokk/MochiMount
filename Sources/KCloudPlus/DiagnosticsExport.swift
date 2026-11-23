import AppKit
import UniformTypeIdentifiers

extension CloudModel {
    /// Use an allowlist of status fields. Event details and error strings may contain user filenames or server URLs.
    func diagnosticsReport(at now: Date = Date()) -> String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发构建"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "开发构建"
        let finder = nativeFinderEnabled ? "已启用" : (nativeFinderRegistered ? "等待启用" : "未启用")
        let warnings = events.filter { $0.level == .warning }.count
        let failures = events.filter { $0.level == .error }.count
        let lastFailure = events.first { $0.level == .error }?.date.ISO8601Format() ?? "无"
        return """
        MochiMount 诊断摘要
        导出时间  \(now.ISO8601Format())
        应用版本  \(version)（构建 \(build)）
        系统版本  \(ProcessInfo.processInfo.operatingSystemVersionString)
        已保存连接  \(isConfigured ? "是" : "否")
        访达位置  \(finder)
        连接状态  \(connectionHealth.title)
        访达权限  \(savedReadOnly ? "只读" : "按云端授权读写")
        最近连接检查  \(lastCheck?.ISO8601Format() ?? "尚无记录")
        下次恢复尝试  \(nextRecoveryAt?.ISO8601Format() ?? "未安排")
        普通下载保留  \(savedFinderCacheHours) 小时
        本次运行最近 \(events.count) 条记录  \(warnings) 条警告，\(failures) 条错误
        最近记录到的错误  \(lastFailure)

        """
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.title = "导出诊断摘要"
        panel.nameFieldStringValue = "MochiMount-诊断摘要.txt"
        panel.allowedContentTypes = [.plainText]
        panel.begin { [weak self] response in
            guard response == .OK, let self, let file = panel.url else { return }
            do { try self.diagnosticsReport().write(to: file, atomically: true, encoding: .utf8) }
            catch { NSApp.presentError(error) }
        }
    }
}
