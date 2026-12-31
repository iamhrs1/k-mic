import Foundation
import Security

/// Remembers the PC. The key belongs in the keychain. With some kinds of signing an app has no keychain;
/// then it goes into a protected file that only this app can read.
enum Store {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "pairing", kSecAttrAccount as String: "pc"]

    private static var file: URL { URL.applicationSupportDirectory.appending(path: "pairing.json") }

    static func load() -> Wire.Pairing? {
        var found: CFTypeRef?
        let search = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        let kept = SecItemCopyMatching(search as CFDictionary, &found) == errSecSuccess ? found as? Data : nil
        guard let data = kept ?? (try? Data(contentsOf: file)) else { return nil }
        return try? JSONDecoder().decode(Wire.Pairing.self, from: data)
    }

    static func remove() {
        SecItemDelete(query as CFDictionary)
        try? FileManager.default.removeItem(at: file)
    }

    static func save(_ pairing: Wire.Pairing) {
        guard let data = try? JSONEncoder().encode(pairing) else { return }
        SecItemDelete(query as CFDictionary)
        // Must be readable while the iPhone is locked, but never leaves it with a backup.
        let item = query.merging([kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        if SecItemAdd(item as CFDictionary, nil) == errSecSuccess {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var place = file, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? place.setResourceValues(values)
    }
}
