import Foundation
import Security

actor KeychainStore: KeyStore {
    private let service: String
    init(bundleID: String) { service = bundleID + ".assistant" }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "anthropic"]
    }
    func hasKey() throws -> Bool { try check(SecItemCopyMatching(query as CFDictionary, nil)) }

    func apiKey() throws -> String? {
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        guard try check(SecItemCopyMatching(lookup as CFDictionary, &result)), let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    func setKey(_ key: String?) throws {
        guard let key, !key.isEmpty else {
            _ = try check(SecItemDelete(query as CFDictionary))
            return
        }
        let data = [kSecValueData as String: Data(key.utf8)]
        if try !check(SecItemUpdate(query as CFDictionary, data as CFDictionary)) {
            _ = try check(SecItemAdd(query.merging(data) { _, value in value } as CFDictionary, nil))
        }
    }
    private func check(_ status: OSStatus) throws -> Bool {
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw AccessError() }
        return true
    }

    private struct AccessError: LocalizedError {
        var errorDescription: String? { "无法访问密钥。请解锁钥匙串或检查访问权限后重试。" }
    }
}
