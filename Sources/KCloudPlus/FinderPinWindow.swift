import AppKit
import SwiftUI

@MainActor
final class FinderPinWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let closed: () -> Void

    init(cloud: CloudModel, ticket: UUID, closed: @escaping () -> Void) {
        self.closed = closed
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 230),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        let account = cloud.savedConnectionID
        window.title = tr("保留到指定日期")
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PinDateForm(load: {
            guard let account, cloud.savedConnectionID == account else { throw CloudFailure(tr("请先连接所选项目所属的账号。")) }
            return try await NativeProviderHost.pinSelection(account: account, ticket: ticket)
        }, apply: { date in
            guard let account, cloud.savedConnectionID == account else { throw CloudFailure(tr("账号已切换。请在访达重新选择项目。")) }
            try await NativeProviderHost.setDeadline(account: account, ticket: ticket, until: date)
        }, close: { [weak self] in self?.window.close() }))
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) { closed() }
}

private struct PinDateForm: View {
    let load: () async throws -> FinderPinSelection
    let apply: (Date) async throws -> Void
    let close: () -> Void
    @ViewState private var selection: FinderPinSelection?
    @ViewState private var date = Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()
    @ViewState private var busy = false
    @ViewState private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let selection {
                Text(selection.count == 1 ? selection.firstName : tr("已选 \(selection.count) 项")).font(.headline).lineLimit(1)
            } else if error.isEmpty { ProgressView().controlSize(.small) }
            DatePicker(tr("离线保留至"), selection: $date, in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
            Text(tr("所选文件和文件夹将保留至该日结束，之后恢复原有保留策略。"))
                .font(.callout).foregroundStyle(.secondary)
            if !error.isEmpty { Text(error).foregroundStyle(.orange).font(.caption) }
            Spacer()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(busy || !error.isEmpty ? tr("关闭") : tr("取消"), action: close)
                Button(tr("确认保留")) {
                    guard let end = Calendar.current.dateInterval(of: .day, for: date)?.end else { return }
                    busy = true
                    Task {
                        do { try await apply(end); close() }
                        catch { self.error = error.localizedDescription; busy = false }
                    }
                }.keyboardShortcut(.defaultAction).disabled(selection == nil || busy || !error.isEmpty)
            }
        }.padding(20)
        .task {
            do {
                let current = try await load()
                try Task.checkCancellation()
                selection = current
                if let deadline = current.currentDeadline { date = deadline.addingTimeInterval(-1) }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
