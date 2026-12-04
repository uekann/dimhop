import Foundation
import Security

enum Credentials {
    private static func query(_ profile: Configuration.Remote) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dimhop.\(profile.type.rawValue).\(profile.host ?? "").\(profile.port ?? profile.defaultPort)",
         kSecAttrAccount as String: profile.user ?? profile.id]
    }

    static func password(for profile: Configuration.Remote) throws -> String? {
        try read(query(profile))
    }

    private static func read(_ query: [String: Any]) throws -> String? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw DimhopError("Keychain · \(status)")
        }
        return password
    }

    static func save(_ password: String, for profile: Configuration.Remote) throws {
        let attributes = query(profile)
        if password.isEmpty {
            let status = SecItemDelete(attributes as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw DimhopError("Keychain · \(status)") }
            return
        }
        let data = Data(password.utf8)
        guard data.count <= 3000, !password.contains("\n"), !password.contains("\r") else {
            throw DimhopError(tr("パスワードを 3,000 バイト以下の単一行で入力してください。", "Enter a single-line password of at most 3,000 bytes."))
        }
        let updated = SecItemUpdate(attributes as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw DimhopError("Keychain · \(updated)") }
        var entry = attributes
        entry[kSecValueData as String] = data
        let added = SecItemAdd(entry as CFDictionary, nil)
        guard added == errSecSuccess else { throw DimhopError("Keychain · \(added)") }
    }
}
