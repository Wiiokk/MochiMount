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
