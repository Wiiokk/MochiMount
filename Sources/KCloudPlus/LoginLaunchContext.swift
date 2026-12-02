import AppKit
import CoreServices

enum LoginLaunchContext {
    /// Capture in applicationDidFinishLaunching. The event may already be gone on the next main-queue turn.
    @MainActor static var currentIsLoginItem: Bool {
        isLoginItem(NSAppleEventManager.shared().currentAppleEvent)
    }

    static func isLoginItem(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication else {
            return false
        }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
