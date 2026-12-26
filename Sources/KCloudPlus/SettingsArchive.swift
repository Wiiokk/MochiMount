import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

/// Portable preferences intentionally omit login secrets, bookmarks, mount location,
/// macOS permissions, recovery journals and the ability to turn off read-only mode.
struct SettingsArchive: Codable {
    let format: Int
    let owner: Data
    let favorites: [[String]]
    let rules: [FinderTrashFolder]?
    let cacheHours: Int
    let diskGiB: Int
    let interval: Int
    let autoRecover: Bool
    let mountOnLaunch: Bool
    let quietLogin: Bool
    let mode: NetworkMode
    let automatic: Bool
    let hideNames: Bool
    let upload: Int
    let download: Int

    static func identity(_ profile: ConnectionProfile) -> Data {
        Data(SHA256.hash(data: Data((profile.endpoint.absoluteString + "\0" + profile.username).utf8)))
    }

    func validate(_ profile: ConnectionProfile) throws {
        guard format == 1, Self.identity(profile) == owner,
              MountPreferences.finderCacheHourChoices.contains(cacheHours),
              CacheDiskPressure.supportedGiB.contains(diskGiB),
              MountPreferences.healthIntervalChoices.contains(interval),
              [0,1,2,5,10,20,50,100].contains(upload), [0,1,2,5,10,20,50,100].contains(download),
              favorites.allSatisfy({ !$0.isEmpty && $0.allSatisfy(DropDestinations.validComponent) && !BrowserSafety.possibleVault($0) }),
              (rules ?? []).allSatisfy({ !$0.path.isEmpty && $0.path.allSatisfy(DropDestinations.validComponent)
                && !BrowserSafety.possibleVault($0.path) && $0.history?.valid != false }) else {
            throw CloudFailure(tr("设置包无效，或与当前 WebDAV 账号及服务器不匹配。"))
        }
    }
}

@MainActor struct PortableSettings: View {
    @ObservedObject var cloud: CloudModel
    @ObservedObject private var policy = NetworkPolicy.shared
    @ViewState private var operation: Operation?
    @ViewState private var status = ""
    @ViewState private var clear = false
    private enum Operation: String, Identifiable {
        case export = "导出设置", restore = "导入设置"
        var id: String { rawValue }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("可迁移常用目录、网络和缓存偏好。访达已启用时也会备份保护规则。不会导出应用密码、系统权限或文件内容。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(tr("导出设置…")) { operation = .export }
                Button(tr("导入设置…")) { operation = .restore }
                Spacer()
                Button(tr("清除本机搜索索引…")) { clear = true }
            }.mochiSecondaryControl().disabled(!cloud.isConfigured || cloud.isBusy)
            if !status.isEmpty { Text(status).font(Workbench.note).textSelection(.enabled) }
        }.padding(.vertical, 12)
        .alert(tr("清除当前账号的搜索索引？"), isPresented: $clear) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("清除"), role: .destructive) {
                guard let account = cloud.savedConnectionID else { return }
                Task {
                    do { try await SearchIndex.shared.clear(account); status = tr("已清除。下次搜索会从访达缓存重建索引。") }
                    catch { status = error.localizedDescription }
                }
            }
        }
        .sheet(item: $operation) { action in
            ArchivePassword(title: MochiLanguage.label(action.rawValue), exporting: action == .export) { password in
                if action == .export { try await write(password) } else { try await read(password) }
            }
        }
    }

    private func write(_ pass: String) async throws {
        guard let profile = cloud.savedProfile else { throw FileCacheError.unavailable }
        let key = profile.credentialID
        let folders: [FinderTrashFolder]? = cloud.nativeFinderEnabled
            ? try await NativeProviderHost.protectedTrash(account: key, .init(action: .rules)).folders : nil
        guard profile == cloud.savedProfile else { throw FileCacheError.remoteChanged }
        let bundle = SettingsArchive(format: 1, owner: SettingsArchive.identity(profile),
            favorites: DropDestinations().favorites(for: key), rules: folders, cacheHours: cloud.savedFinderCacheHours,
            diskGiB: cloud.savedDiskReserveGiB, interval: cloud.healthIntervalSeconds,
            autoRecover: cloud.reconnectAfterInterruption, mountOnLaunch: cloud.mountOnLaunch,
            quietLogin: LoginWindowPreference.isEnabled(), mode: policy.mode, automatic: policy.automatic,
            hideNames: policy.privateMenu, upload: policy.upload, download: policy.download)
        let payload = try await Task.detached { try ProtectedJournalPackage.seal(JSONEncoder().encode(bundle), password: pass) }.value
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MochiMount.mochiprefs"
        guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
        try payload.write(to: url, options: .atomic)
        status = tr("已加密导出 \(bundle.favorites.count) 个常用目录、\(folders?.count ?? 0) 条保护规则及偏好设置。")
    }

    private func read(_ pass: String) async throws {
        guard let profile = cloud.savedProfile else { throw FileCacheError.unavailable }
        let key = profile.credentialID
        let panel = NSOpenPanel()
        panel.title = tr("选择 MochiMount 设置包")
        panel.allowedContentTypes = [UTType(filenameExtension: "mochiprefs") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let data = try input.read(upToCount: ProtectedJournalPackage.maximum + 1) ?? Data()
        let bundle = try await Task.detached {
            try JSONDecoder().decode(SettingsArchive.self, from: ProtectedJournalPackage.open(data, password: pass))
        }.value
        try bundle.validate(profile)
        let rules = bundle.rules ?? []
        if !rules.isEmpty && (!cloud.nativeFinderEnabled || cloud.savedReadOnly) {
            throw CloudFailure(tr("此包包含保护规则。请启用对应的可写访达位置后再导入。"))
        }
        let prompt = NSAlert()
        prompt.messageText = tr("合并常用目录和保护规则？")
        prompt.informativeText = tr("将合并 \(bundle.favorites.count) 个常用目录及 \(rules.count) 条规则，已存在的规则优先。网络、缓存和启动偏好会被替换。只读模式与钥匙串保持原样。")
        prompt.addButton(withTitle: tr("取消"))
        prompt.addButton(withTitle: tr("导入"))
        guard prompt.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
        guard profile == cloud.savedProfile, !cloud.isBusy else { throw FileCacheError.remoteChanged }
        if !rules.isEmpty {
            _ = try await NativeProviderHost.protectedTrash(account: key, .init(action: .importRules, importedFolders: rules))
        }
        guard profile == cloud.savedProfile, !cloud.isBusy else { throw CloudFailure(tr("连接已变化，请在原账号检查合并的规则。其余设置未导入。")) }
        cloud.healthIntervalSeconds = bundle.interval
        cloud.finderCacheHours = bundle.cacheHours
        cloud.diskReserveGiB = bundle.diskGiB
        cloud.reconnectAfterInterruption = bundle.autoRecover
        cloud.mountOnLaunch = bundle.mountOnLaunch
        cloud.saveSettings()
        if let error = cloud.settingsFailure { throw CloudFailure(tr("保护规则已合并，其他设置保存失败。\(error)")) }
        let destinations = DropDestinations()
        try destinations.replaceFavorites(destinations.favorites(for: key) + bundle.favorites, account: key)
        UserDefaults.standard.set(bundle.quietLogin, forKey: LoginWindowPreference.key)
        policy.mode = bundle.mode; policy.automatic = bundle.automatic; policy.privateMenu = bundle.hideNames
        policy.upload = bundle.upload; policy.download = bundle.download
        status = tr("设置已导入，常用目录和保护规则已合并。")
    }
}

@MainActor private struct ArchivePassword: View {
    let title: String
    let exporting: Bool
    let apply: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var secret = ""
    @ViewState private var repeatSecret = ""
    @ViewState private var busy = false
    @ViewState private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "lock.doc").font(Workbench.title)
            Text(exporting ? tr("请设置独立口令。导入时需要相同口令，应用不会保存它。") : tr("输入导出设置时使用的口令，再选择设置包。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone)
            SecureField(tr("设置包口令，至少 10 个字符"), text: $secret)
            if exporting { SecureField(tr("再次输入口令"), text: $repeatSecret) }
            if !error.isEmpty { Text(error).font(Workbench.note).foregroundStyle(Workbench.warning) }
            HStack {
                Button(tr("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(tr("继续…")) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do { try await apply(secret); dismiss() }
                        catch is CancellationError { dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(secret.count < 10 || (exporting && secret != repeatSecret)).keyboardShortcut(.defaultAction)
            }
        }.frame(width: 370).padding(22).disabled(busy).interactiveDismissDisabled(busy)
    }
}
