import AppKit
import SwiftUI

@MainActor
final class FinderVerificationWindow: NSObject, NSWindowDelegate {
    private let model = VerificationModel()
    private let window: NSWindow
    private var work: Task<Void, Never>?
    private let onClose: () -> Void

    init(cloud: CloudModel, workspace: WorkspaceModel, ticket: UUID, onClose: @escaping () -> Void) {
        self.onClose = onClose
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 310),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = tr("验证云端副本")
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VerificationView(model: model, dismiss: { [weak self] in self?.window.close() }))
        window.center()
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        work = Task { await model.run(cloud: cloud, workspace: workspace, ticket: ticket) }
    }

    func windowWillClose(_ notification: Notification) {
        work?.cancel()
        onClose()
    }
}

@MainActor
private final class VerificationModel: ObservableObject {
    enum Status { case preparing, reading, matched, changed, missingBaseline, failed }
    @Published var status = Status.preparing
    @Published var name = ""
    @Published var fraction: Double?
    @Published var checkedAt: Date?
    @Published var baseline: UploadBaseline?
    @Published var readback: UploadFingerprint?
    @Published var error = ""

    var active: Bool { status == .preparing || status == .reading }
    var title: String {
        switch status {
        case .preparing: return tr("正在获取访达所选文件…")
        case .reading: return tr("正在读取云端内容…")
        case .matched: return tr("内容已验证")
        case .changed: return tr("云端内容与上传原件不同")
        case .missingBaseline: return tr("已读回云端文件，缺少上传时的原件指纹")
        case .failed: return tr("未能完成校验")
        }
    }

    func run(cloud: CloudModel, workspace: WorkspaceModel, ticket: UUID) async {
        do {
            guard let account = cloud.savedConnectionID else { throw CloudFailure(tr("请先连接这个文件所属的账号。")) }
            let target = try await NativeProviderHost.verificationTarget(account: account, ticket: ticket)
            guard target.purpose == nil || target.purpose == "verify" else { throw CloudFailure(tr("请在访达重新选择文件。")) }
            try Task.checkCancellation()
            let c = try cloud.accessCredentials()
            guard c.connectionID == account else { throw CloudFailure(tr("连接已切换。请在访达中重新选择文件。")) }
            try DAVFiles.validateTarget(target.remote, under: c.endpoint)
            name = target.remote.lastPathComponent
            baseline = try AppUploadBaselines().latest(for: target, account: account)
            guard let entry = try await DAVFiles.metadata(at: target.remote, credentials: c), !entry.isDirectory else {
                throw CloudFailure(tr("云端找不到选中的文件，可能已被移动或删除。"))
            }
            status = .reading
            let proof = try await ManagedUpload.readback(entry, credentials: c) { [weak self] done, total in
                guard let total, total > 0 else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.status == .reading else { return }
                    self.fraction = max(self.fraction ?? 0, min(1, Double(done) / Double(total)))
                }
            }
            try Task.checkCancellation()
            readback = proof
            checkedAt = Date()
            guard cloud.savedConnectionID == account else { throw CloudFailure(tr("连接已切换，请重新检查。")) }
            status = baseline.map { $0.fingerprint == proof ? .matched : .changed } ?? .missingBaseline
            if let baseline {
                workspace.recordContentCheck(target: target, account: account, baseline: baseline, readback: proof)
            }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            checkedAt = Date()
            status = .failed
        }
    }
}

private struct VerificationView: View {
    @ObservedObject var model: VerificationModel
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.name.isEmpty {
                Label(model.name, systemImage: "doc").font(.headline).lineLimit(1).truncationMode(.middle)
            }
            Text(model.title).font(.title3.weight(.semibold))
                .foregroundStyle(model.status == .changed || model.status == .failed ? Workbench.warning : .primary)
            if model.active {
                if let value = model.fraction { ProgressView(value: value) } else { ProgressView().controlSize(.small) }
            } else if model.status == .failed {
                Text(model.error).foregroundStyle(.secondary)
            } else if let proof = model.readback {
                Text(tr("云端 SHA-256 · ") + ByteCountFormatter.string(fromByteCount: proof.bytes, countStyle: .file))
                    .font(Workbench.meta).foregroundStyle(.secondary)
                digest(proof)
                if let baseline = model.baseline {
                    Text(tr("原件上传于 ") + baseline.uploadedAt.formatted(date: .numeric, time: .standard)).font(Workbench.meta)
                    if model.status == .changed { digest(baseline.fingerprint) }
                } else {
                    Text(tr("此文件可能由较早版本或其他设备上传。可以复制上方 SHA-256 与原件核对。"))
                        .font(Workbench.note).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            HStack {
                if let date = model.checkedAt {
                    Text(tr("校验时间 ") + date.formatted(date: .numeric, time: .standard))
                        .font(Workbench.meta).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.active ? tr("取消") : tr("完成"), action: dismiss).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func digest(_ proof: UploadFingerprint) -> some View {
        Text(proof.hex).font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}
