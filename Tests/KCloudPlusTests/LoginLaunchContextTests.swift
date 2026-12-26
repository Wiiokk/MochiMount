import AppKit
import CoreServices
import Testing
@testable import KCloudPlus

struct LoginLaunchContextTests {
    private func event(_ id: AEEventID = kAEOpenApplication, eventClass: AEEventClass = kCoreEventClass,
                       property: OSType? = nil) -> NSAppleEventDescriptor {
        let result = NSAppleEventDescriptor(eventClass: eventClass, eventID: id, targetDescriptor: nil,
                                            returnID: AEReturnID(kAutoGenerateReturnID),
                                            transactionID: AETransactionID(kAnyTransactionID))
        if let property {
            result.setParam(NSAppleEventDescriptor(enumCode: property), forKeyword: keyAEPropData)
        }
        return result
    }

    @Test func loginItemOpenApplication() {
        #expect(LoginLaunchContext.isLoginItem(event(property: keyAELaunchedAsLogInItem)))
    }

    @Test func quietLoginSkipsWorkspaceButExplicitLaunchAndOptOutShowIt() {
        #expect(!WindowDockPresence.showWorkspaceAtLaunch(loginItem: true, hideAtLogin: true, finderAction: false))
        #expect(WindowDockPresence.showWorkspaceAtLaunch(loginItem: true, hideAtLogin: false, finderAction: false))
        #expect(WindowDockPresence.showWorkspaceAtLaunch(loginItem: false, hideAtLogin: true, finderAction: false))
        #expect(!WindowDockPresence.showWorkspaceAtLaunch(loginItem: false, hideAtLogin: false, finderAction: true))
    }

    @Test func minimizedAndOrdinaryWindowsKeepDockButPanelsAndOrderedOutWindowsDoNot() {
        let style: NSWindow.StyleMask = [.closable, .titled, .miniaturizable, .resizable]
        #expect(WindowDockPresence.keepsDock(style: style, auxiliary: false, visible: true, minimized: false))
        #expect(WindowDockPresence.keepsDock(style: style, auxiliary: false, visible: false, minimized: true))
        #expect(!WindowDockPresence.keepsDock(style: style, auxiliary: false, visible: false, minimized: false))
        #expect(!WindowDockPresence.keepsDock(style: style, auxiliary: true, visible: true, minimized: false))
        #expect(!WindowDockPresence.keepsDock(style: .borderless, auxiliary: false, visible: true, minimized: false))
    }

    @Test func ordinaryLaunchAndServiceDoNotHideTheWindow() {
        #expect(!LoginLaunchContext.isLoginItem(nil))
        #expect(!LoginLaunchContext.isLoginItem(event()))
        #expect(!LoginLaunchContext.isLoginItem(event(property: keyAELaunchedAsServiceItem)))
        let restored = event()
        restored.setParam(NSAppleEventDescriptor(enumCode: OSType(kAEYes)), forKeyword: keyAERestoreAppState)
        #expect(!LoginLaunchContext.isLoginItem(restored))
    }

    @Test func otherEventsOrParametersAreNotLoginLaunches() {
        #expect(!LoginLaunchContext.isLoginItem(event(kAEReopenApplication, property: keyAELaunchedAsLogInItem)))
        #expect(!LoginLaunchContext.isLoginItem(event(kAEOpenDocuments, property: keyAELaunchedAsLogInItem)))
        #expect(!LoginLaunchContext.isLoginItem(event(eventClass: kCoreEventClass + 1, property: keyAELaunchedAsLogInItem)))
        let unrelated = event()
        unrelated.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyDirectObject)
        #expect(!LoginLaunchContext.isLoginItem(unrelated))
    }
}
