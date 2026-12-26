import AppKit
import Combine

/// The host starts as a menu-bar agent (LSUIElement), so a login launch never
/// creates a temporary Dock tile. The Finder extension runs independently.
@MainActor
final class WindowDockPresence {
    private var observer: AnyCancellable?
    private var refreshScheduled = false

    nonisolated static func showWorkspaceAtLaunch(loginItem: Bool, hideAtLogin: Bool, finderAction: Bool) -> Bool {
        !finderAction && !(loginItem && hideAtLogin)
    }

    nonisolated static func keepsDock(style: NSWindow.StyleMask, auxiliary: Bool,
                                      visible: Bool, minimized: Bool) -> Bool {
        !auxiliary && style.contains([.titled, .closable]) && (visible || minimized)
    }

    func start() {
        guard observer == nil else { return }
        let events = [
            NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
            NSWindow.willCloseNotification, NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSApplication.didUnhideNotification
        ]
        observer = Publishers.MergeMany(events.map { NotificationCenter.default.publisher(for: $0) })
            .sink { [weak self] _ in self?.scheduleRefresh() }
        scheduleRefresh()
    }

    func stop() { observer = nil }

    func prepareForWorkspace() {
        setPolicy(.regular)
        if NSApp.isHidden { NSApp.unhide(nil) }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // willClose precedes removal from NSApp.windows. Search can instead
        // order out its window without closing it. Re-read on the next turn.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            // Command-H hides the whole application. Leave the Dock available
            // so the user can bring back its open windows.
            guard self.observer != nil, !NSApp.isHidden, NSApp.modalWindow == nil else { return }
            let hasWindow = NSApp.windows.contains { window in
                Self.keepsDock(style: window.styleMask,
                               auxiliary: window is NSPanel || window.isSheet || window.parent != nil,
                               visible: window.isVisible, minimized: window.isMiniaturized)
            }
            self.setPolicy(hasWindow ? .regular : .accessory)
        }
    }

    private func setPolicy(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
    }
}
