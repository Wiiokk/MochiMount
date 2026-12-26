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
        guard !value.isEmpty, value.count <= 1024, salt.count == saltLength else { throw CloudFailure(tr("恢复口令长度不符合要求。")) }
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
        guard status == kCCSuccess else { throw CloudFailure(tr("无法生成恢复密钥。")) }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ data: Data, password: String) throws -> Data {
        guard password.count >= 10, data.count <= 720 * 1024 else { throw CloudFailure(tr("请使用至少 10 个字符的口令。")) }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let prefix = header + salt
        guard let box = try AES.GCM.seal(data, using: key(password, salt: salt), authenticating: prefix).combined else {
            throw CloudFailure(tr("无法加密恢复记录。"))
        }
        return prefix + box
    }

    static func open(_ package: Data, password: String) throws -> Data {
        let split = header.count + saltLength
        guard package.count >= split + 28, package.count <= maximum, package.starts(with: header) else {
            throw CloudFailure(tr("这不是支持的 MochiMount 恢复记录。"))
        }
        do {
            let salt = Data(package.dropFirst(header.count).prefix(saltLength))
            let sealed = try AES.GCM.SealedBox(combined: package.dropFirst(split))
            return try AES.GCM.open(sealed, using: key(password, salt: salt), authenticating: package.prefix(split))
        } catch { throw CloudFailure(tr("口令不正确或文件已损坏，未导入任何内容。")) }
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
            content.title = tr("最近删除 · 到期提醒")
            content.body = tr("\(entries.count) 项将在 \(date.formatted(date: .abbreviated, time: .omitted)) 到期，可在最近删除中恢复或延期。")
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
            Label(tr("历史版本"), systemImage: "clock.arrow.circlepath").font(Workbench.title)
            Text(tr("123云盘 / ") + folder.path.joined(separator: " / ")).font(Workbench.note)
                .foregroundStyle(Workbench.stone).lineLimit(2).truncationMode(.middle)
            VStack(spacing: 12) {
                HStack {
                    Text(tr("覆盖文件时保留旧版")).font(Workbench.label)
                    Spacer()
                    Toggle(tr("覆盖文件时保留旧版"), isOn: $enabled).toggleStyle(.switch).labelsHidden()
                }
                Divider()
                options(tr("每个文件"), choices: [3, 5, 10], suffix: tr(" 版"), choice: $policy.count)
                options(tr("保留时间"), choices: [7, 14, 30, 90], suffix: tr(" 天"), choice: $policy.days)
                options(tr("目录云端预算"), choices: [1, 5, 10, 50, 100], suffix: " GiB", choice: $policy.limitGiB)
            }.padding(16).mochiPaper()
            Text(tr("只保留本机通过 MochiMount 替换的旧文件。5 分钟内多次编辑保留最初版本。单份超出预算时仍保留最新一份。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Text(tr("关闭后不再按本规则保存新版，上级规则仍可能生效。已保存记录保留至到期。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("取消")) { dismiss() }.mochiSecondaryControl().keyboardShortcut(.cancelAction)
                Button(tr("保存")) { dismiss(); save(enabled ? policy : nil) }.buttonStyle(MochiButtonStyle()).keyboardShortcut(.defaultAction)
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
            Label(importing ? tr("导入恢复记录") : tr("导出加密记录"), systemImage: "lock.doc").font(Workbench.title)
            Text(importing ? tr("仅合并相同账号和授权目录的规则及有效记录。导入会回读副本。到期和清理仍由原 Mac 管理，期限为导出时快照。")
                 : tr("包含保护规则及可恢复项目的索引，不含文件内容或账号密码。请单独保管口令，遗失后无法解密。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            SecureField(tr("恢复口令（至少 10 个字符）"), text: $password)
            if !importing { SecureField(tr("再次输入恢复口令"), text: $confirm) }
            HStack {
                Spacer()
                Button(tr("取消")) { dismiss() }.mochiSecondaryControl().keyboardShortcut(.cancelAction)
                Button(importing ? tr("选择记录…") : tr("选择保存位置…")) {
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

// A SwiftUI drawing keeps the dial sharp on non-Retina monitors and in high contrast.
private struct VaultDial: View {
    let held: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast
    private var accent: Color { held ? Workbench.warning : Workbench.verified }
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(LinearGradient(colors: [Workbench.binder, Workbench.sand],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(Workbench.border))
            Circle().fill(Workbench.inset).padding(6)
                .shadow(color: .black.opacity(0.16), radius: 1, y: 1)
            ZStack {
                ForEach(0..<24, id: \.self) { tick in
                    Capsule().fill(tick % 6 == 0 ? accent : Workbench.stone.opacity(contrast == .increased ? 1 : 0.56))
                        .frame(width: tick % 6 == 0 ? 2 : 1, height: tick % 6 == 0 ? 4 : 2)
                        .offset(y: -16).rotationEffect(.degrees(Double(tick) * 15))
                }
            }.rotationEffect(.degrees(held ? 0 : 36)).animation(still ? nil : .smooth(duration: 0.4), value: held)
            Circle().fill(accent.opacity(0.10)).padding(14)
            Image(systemName: held ? "lock.fill" : "checkmark.shield.fill")
                .font(.system(size: 15, weight: .medium)).foregroundStyle(accent)
                .contentTransition(still ? .identity : .symbolEffect(.replace))
        }.frame(width: 52, height: 52).accessibilityHidden(true)
    }
}

struct VaultSafetyPanel: View {
    let state: FinderTrashSnapshot
    let readOnly: Bool
    let action: (FinderTrashRequest) -> Void
    @ViewState private var review: FinderSafetyHold?
    @ViewState private var more = false

    var body: some View {
        let hold = state.safetyHold
        let scoped = hold?.event == .tree
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                VaultDial(held: hold != nil || readOnly)
                VStack(alignment: .leading, spacing: 5) {
                    Text(hold == nil ? (readOnly ? tr("只读连接") : tr("访达写入保护")) : (scoped ? tr("已拦截文件夹删除") : tr("访达写入已暂停")))
                        .font(Workbench.title).foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
                    Text(hold?.reason ?? tr("覆盖时暂存旧版，回读新版后核对 SHA-256。"))
                        .font(Workbench.note).foregroundStyle(hold == nil ? Workbench.stone : Workbench.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let hold {
                    Button(scoped ? tr("复核删除…") : tr("复核并恢复…")) { review = hold }.buttonStyle(MochiButtonStyle()).disabled(readOnly)
                } else if !readOnly {
                    Button { action(.init(action: .pauseWrites)) } label: {
                        Label(tr("暂停访达写入"), systemImage: "lock")
                    }.mochiSecondaryControl().fixedSize()
                }
            }
            if let hold {
                if !hold.path.isEmpty {
                    Text(tr("123云盘 / ") + hold.path.joined(separator: " / ")).font(Workbench.label)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                Text(hold.date.formatted() + (hold.count > 1 ? tr(" · \(hold.count) 项") : "") +
                     (scoped ? tr(" · 已阻止删除，其他文件可继续同步。拖到桌面时，访达可能会要求移除云端原件。") : tr(" · 新的访达写入已暂停，进行中的操作仍可能完成。")))
                    .font(Workbench.note).foregroundStyle(Workbench.warning).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            DisclosureGroup(isExpanded: $more) {
                Text(tr("60 秒内删除或覆盖达到 30 个不同路径、变更 8 个扩展名或以空文件替换非空文件时，暂停后续访达写入。删除直接包含至少 30 项的目录会单独拦截。已经完成的操作不会自动撤回。仅限这台 Mac，无法拦截网页或其他设备。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 5)
            } label: {
                Text(tr("哪些操作会被拦下？")).font(Workbench.label)
            }
            if state.items.contains(where: { $0.managedElsewhere == true }) {
                Label(tr("导入记录由原 Mac 管理到期和清理，期限为导出时快照。请及时另存重要副本。"), systemImage: "macbook")
                    .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading).mochiPaper(cornerRadius: 16)
        .alert(scoped ? tr("保留云端文件夹？") : tr("恢复这台 Mac 的访达写入？"), isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
               presenting: review) { hold in
            Button(scoped ? tr("取消") : tr("保持暂停"), role: .cancel) {}
            Button(scoped ? tr("保留云端") : tr("仅恢复写入")) { action(.init(action: .resumeWrites, id: hold.id)) }
            if hold.singleException {
                Button(scoped ? tr("允许一次删除") : tr("恢复并允许本次操作"), role: .destructive) {
                    action(.init(action: .resumeWrites, id: hold.id, allowOnce: true))
                }
            }
        } message: { hold in
            let subject = hold.path.isEmpty ? "" : "“" + hold.path.joined(separator: "/") + "”\n"
            let reason = scoped ? tr("保留云端不会上传桌面文件。仅当你确定要删除时，才允许一次删除，并在 60 秒内从访达重试。") : hold.singleException
                ? tr("仅恢复写入会继续拦截此操作。允许本次操作后，可在 60 秒内对同一路径重试一次。")
                : tr("恢复后，访达可能继续提交原队列中的任务。请先核对本机与云端的改动。")
            Text(subject + hold.reason + tr("。\n") + reason)
        }
    }
}

struct ArchiveVersionComparison: View {
    let first: FinderTrashItem
    let second: FinderTrashItem

    static func difference(_ older: FinderTrashItem, _ newer: FinderTrashItem) -> String {
        guard let a = older.bytes, let b = newer.bytes, a >= 0, b >= 0 else { return tr("大小未知") }
        guard a != b else { return tr("大小相同") }
        return (b > a ? tr("增加 ") : tr("减少 ")) + WorkspaceFormat.bytes(max(a,b) - min(a,b))
    }

    var body: some View {
        let same = first.digest != nil && first.digest == second.digest
        let complete = first.digest != nil && second.digest != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(complete ? (same ? tr("内容相同") : tr("内容不同")) : tr("缺少指纹"), systemImage: "arrow.left.arrow.right")
                    .font(Workbench.label).foregroundStyle(same ? Workbench.verified : Workbench.ink)
                Spacer()
                Text(Self.difference(second, first)).font(Workbench.note.monospacedDigit()).foregroundStyle(Workbench.stone)
            }
            Divider()
            ForEach([first,second]) { row in
                let digest = row.digest?.map { String(format: "%02x", $0) }.joined() ?? "—"
                HStack {
                    Text(row.deleted.formatted()).font(Workbench.note.monospacedDigit())
                    Spacer()
                    Text(String(digest.prefix(16))).font(Workbench.note.monospaced()).textSelection(.enabled).help(digest)
                }
            }
            Text(tr("按归档时的 SHA-256 比对。快速查看或另存时会完整回读并复核。"))
                .font(Workbench.meta).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).mochiPaper()
    }
}
