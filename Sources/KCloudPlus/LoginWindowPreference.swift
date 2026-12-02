import Foundation

enum LoginWindowPreference {
    static let key = "MochiMount.hideMainWindowAtLogin"
    static let defaultValue = true

    static func isEnabled(in store: UserDefaults = .standard) -> Bool {
        store.object(forKey: key) as? Bool ?? defaultValue
    }
}
