import Foundation
import LocalAuthentication
import Security

/// Both executables use the user's login keychain. A background File Provider callback
/// must never put up an authentication window, including on the legacy macOS ACL path.
enum QuietKeychain {
    private static let interactionPolicy = SecKeychainSetUserInteractionAllowed(false)

    static func query(service: String, account: String) throws -> [String: Any] {
        guard interactionPolicy == errSecSuccess else { throw problem(interactionPolicy) }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false,
                kSecUseAuthenticationContext as String: context]
    }

    static func problem(_ code: OSStatus) -> NSError {
        let unavailable = [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecNotAvailable].contains(code)
        let detail = unavailable ? MochiLanguage.label(MochiLanguage.inaccessibleKeychain)
            : (SecCopyErrorMessageString(code, nil) as String? ?? tr("钥匙串错误（\(code)）。"))
        return NSError(domain: NSOSStatusErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: detail])
    }

    static func read(service: String, account: String) throws -> Data? {
        var query = try query(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw problem(status) }
        return data
    }

    /// A new slot is created only if a previous ad-hoc build's record is inaccessible.
    /// UserDefaults stores opaque slot references. Keychain stores the secret bytes.
    static func save(_ bytes: Data, label: String, service: String, account: String) throws {
        let prefs = UserDefaults.standard
        let key = service + ".slots." + account
        let history = prefs.stringArray(forKey: key) ?? []
        let current = history.first ?? account
        var old: Data?
        var useFresh = false
        do { old = try read(service: service, account: current) }
        catch let e as NSError where e.domain == NSOSStatusErrorDomain && [Int(errSecAuthFailed), Int(errSecInteractionNotAllowed)].contains(e.code) {
            useFresh = true
        }
        if old == bytes { return }
        if old != nil {
            let q = try query(service: service, account: current)
            let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
            if status == errSecSuccess { return }
            guard [errSecAuthFailed, errSecInteractionNotAllowed, errSecItemNotFound].contains(status) else { throw problem(status) }
            useFresh = true
        }
        let dest = useFresh ? UUID().uuidString : current
        var new = try query(service: service, account: dest)
        new[kSecAttrLabel as String] = label
        new[kSecAttrGeneric as String] = Data(account.utf8)
        new[kSecValueData as String] = bytes
        let status = SecItemAdd(new as CFDictionary, nil)
        guard status == errSecSuccess else { throw problem(status) }
        if dest != current { prefs.set([dest] + (history.isEmpty ? [account] : history), forKey: key) }
    }

    static func current(service: String, account: String) throws -> Data? {
        let key = service + ".slots." + account
        return try read(service: service, account: UserDefaults.standard.stringArray(forKey: key)?.first ?? account)
    }

    static func remove(service: String, account: String) throws {
        let prefs = UserDefaults.standard
        let key = service + ".slots." + account
        let slots = prefs.stringArray(forKey: key) ?? [account]
        var remaining = slots
        for slot in slots.reversed() {
            let status = SecItemDelete(try query(service: service, account: slot) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                // Keep the working credential addressable if an older record cannot be revoked.
                prefs.set(remaining, forKey: key)
                throw problem(status)
            }
            remaining.removeAll { $0 == slot }
        }
        // The broker may be revoking an already disabled extension. Those processes
        // have separate UserDefaults, so identify rotated slots inside Keychain itself.
        var related = try query(service: service, account: account)
        related.removeValue(forKey: kSecAttrAccount as String)
        related[kSecAttrGeneric as String] = Data(account.utf8)
        let status = SecItemDelete(related as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw problem(status) }
        prefs.removeObject(forKey: key)
    }
}
