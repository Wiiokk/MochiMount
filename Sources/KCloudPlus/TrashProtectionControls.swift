import AppKit
import CommonCrypto
import CryptoKit
import SwiftUI
import UserNotifications

/// Versioned, authenticated package. The password and derived key stay out of preferences.
/// Changing KDF parameters requires a new header so older backups remain importable.
enum ProtectedJournalPackage {
    private static let header = Data("MochiRecovery/1\n".utf8)
    private static let saltLength = 16
    static let maximum = 750 * 1024

    private static func key(_ password: String, salt: Data) throws -> SymmetricKey {
        let value = Data(password.precomposedStringWithCanonicalMapping.utf8)
        guard !value.isEmpty, value.count <= 1024, salt.count == saltLength else { throw CloudFailure("恢复口令长度不符合要求。") }
        var bytes = Data(count: 32)
        defer { bytes.resetBytes(in: 0..<32) }
        let status = bytes.withUnsafeMutableBytes { key in
            value.withUnsafeBytes { input in
                salt.withUnsafeBytes { seed in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), input.bindMemory(to: Int8.self).baseAddress,
                                          value.count, seed.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                                          key.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw CloudFailure("无法生成恢复密钥。") }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ data: Data, password: String) throws -> Data {
        guard password.count >= 10, data.count <= 720 * 1024 else { throw CloudFailure("请使用至少 10 个字符的口令。") }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let prefix = header + salt
        guard let box = try AES.GCM.seal(data, using: key(password, salt: salt), authenticating: prefix).combined else {
            throw CloudFailure("无法加密恢复记录。")
        }
        return prefix + box
    }

    static func open(_ package: Data, password: String) throws -> Data {
        let split = header.count + saltLength
        guard package.count >= split + 28, package.count <= maximum, package.starts(with: header) else {
            throw CloudFailure("这不是支持的 MochiMount 恢复记录。")
        }
        do {
            let salt = Data(package.dropFirst(header.count).prefix(saltLength))
            let sealed = try AES.GCM.SealedBox(combined: package.dropFirst(split))
            return try AES.GCM.open(sealed, using: key(password, salt: salt), authenticating: package.prefix(split))
        } catch { throw CloudFailure("口令不正确或文件已损坏，未导入任何内容。") }
    }
}

@MainActor enum FinderTrashReminders {
    static let key = "MochiMount.expiryReminders"
    private static var last: (String, Date)?
    private static var task: Task<Void, Never>?
    private static let identifier = "MochiMount.expiring."

    static func refresh(_ cloud: CloudModel) {
        guard UserDefaults.standard.bool(forKey: key), cloud.nativeFinderEnabled,
              let account = cloud.savedConnectionID, Bundle.main.bundleURL.pathExtension == "app" else { return }
        if last?.0 == account, let date = last?.1, date.timeIntervalSinceNow > -6 * 3600 { return }
        last = (account, Date())
        task?.cancel()
        task = Task {
            guard let snapshot = try? await NativeProviderHost.protectedTrash(account: account, .init(action: .summary)),
                  !Task.isCancelled, account == cloud.savedConnectionID else { return }
            await schedule(snapshot)
        }
    }

    static func update(_ snapshot: FinderTrashSnapshot?) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        task?.cancel()
        task = Task { await schedule(snapshot) }
    }

    private static func schedule(_ state: FinderTrashSnapshot?) async {
        let center = UNUserNotificationCenter.current()
        let previous = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(identifier) }
        guard !Task.isCancelled else { return }
        center.removePendingNotificationRequests(withIdentifiers: previous)
        guard let state, UserDefaults.standard.bool(forKey: key) else { return }
        let dates = state.items.filter { $0.ready && $0.isVersion != true && $0.expires > Date() }.map(\.expires)
        let grouped = Dictionary(grouping: dates) { Calendar.current.startOfDay(for: $0) }
        for date in grouped.keys.sorted().prefix(32) {
            guard !Task.isCancelled, let entries = grouped[date], let first = entries.min() else { continue }
            let id = identifier + String(Int(date.timeIntervalSince1970))
            let content = UNMutableNotificationContent()
            content.title = "最近删除 · 到期提醒"
            content.body = "\(entries.count) 项将在 \(date.formatted(date: .abbreviated, time: .omitted)) 到期，可在最近删除中恢复或延期。"
            let delay = first.timeIntervalSinceNow - 86400
            if delay < 0 {
                let delivered = await center.deliveredNotifications()
                guard !delivered.contains(where: { $0.request.identifier == id }),
                      !UserDefaults.standard.bool(forKey: id) else { continue }
            }
            guard !Task.isCancelled else { return }
            let trigger = delay > 1 ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) : nil
            do {
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
                if trigger == nil { UserDefaults.standard.set(true, forKey: id) }
            } catch { continue }
        }
    }
}

@MainActor struct HistoryRuleEditor: View {
    let folder: FinderTrashFolder
    let save: (FinderVersionPolicy?) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var enabled: Bool
    @ViewState private var policy: FinderVersionPolicy

    init(folder: FinderTrashFolder, save: @escaping (FinderVersionPolicy?) -> Void) {
        self.folder = folder
        self.save = save
        _enabled = ViewState(initialValue: folder.history != nil)
        _policy = ViewState(initialValue: folder.history ?? FinderVersionPolicy())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("历史版本", systemImage: "clock.arrow.circlepath").font(Workbench.title)
            Text("123云盘 / " + folder.path.joined(separator: " / ")).font(Workbench.note)
                .foregroundStyle(Workbench.stone).lineLimit(2).truncationMode(.middle)
            VStack(spacing: 12) {
                HStack {
                    Text("覆盖文件时保留旧版").font(Workbench.label)
                    Spacer()
                    Toggle("覆盖文件时保留旧版", isOn: $enabled).toggleStyle(.switch).labelsHidden()
                }
                Divider()
                options("每个文件", choices: [3, 5, 10], suffix: " 版", choice: $policy.count)
                options("保留时间", choices: [7, 14, 30, 90], suffix: " 天", choice: $policy.days)
                options("目录云端预算", choices: [1, 5, 10, 50, 100], suffix: " GiB", choice: $policy.limitGiB)
            }.padding(16).mochiPaper()
            Text("只保留本机通过 MochiMount 替换的旧文件。5 分钟内多次编辑保留最初版本。单份超出预算时仍保留最新一份。")
                .font(Workbench.note).foregroundStyle(Workbench.stone).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Text("关闭后不再按本规则保存新版，上级规则仍可能生效。已保存记录保留至到期。")
                .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.mochiSecondaryControl().keyboardShortcut(.cancelAction)
                Button("保存") { dismiss(); save(enabled ? policy : nil) }.buttonStyle(MochiButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 416).background(Workbench.background)
    }

    private func options(_ name: String, choices: [Int], suffix: String, choice: Binding<Int>) -> some View {
        HStack {
            Text(name).font(Workbench.label)
            Spacer()
            Picker(name, selection: choice) {
                ForEach(choices, id: \.self) { value in Text("\(value)" + suffix).tag(value) }
            }.labelsHidden().fixedSize().frame(width: 118, alignment: .trailing)
        }.disabled(!enabled)
    }
}

@MainActor struct JournalPasswordSheet: View {
    let importing: Bool
    let submit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var password = ""
    @ViewState private var confirm = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(importing ? "导入恢复记录" : "导出加密记录", systemImage: "lock.doc").font(Workbench.title)
            Text(importing ? "仅向相同账号和授权目录补充缺失的保护规则和未到期记录。导入会回读云端副本，建议连接 Wi-Fi。"
                 : "包含保护规则及可恢复项目的索引，不含文件内容或账号密码。请单独保管口令，遗失后无法解密。")
                .font(Workbench.note).foregroundStyle(Workbench.stone).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            SecureField("恢复口令（至少 10 个字符）", text: $password)
            if !importing { SecureField("再次输入恢复口令", text: $confirm) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.mochiSecondaryControl().keyboardShortcut(.cancelAction)
                Button(importing ? "选择记录…" : "选择保存位置…") {
                    let value = password
                    password = ""; confirm = ""
                    dismiss()
                    submit(value)
                }.buttonStyle(MochiButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(password.count < 10 || (!importing && confirm != password))
            }
        }.padding(22).frame(width: 400).background(Workbench.background)
    }
}
