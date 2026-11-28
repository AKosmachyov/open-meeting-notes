import Foundation
import OSLog
import Security

actor KeychainProviderSecrets: ProviderSecretStore {
    private let service = "dev.openmeetingnotes.provider-credentials"
    private let logger = Logger(subsystem: "OpenMeetingNotes", category: "provider-keychain")

    func put(id: UUID, secret: String) throws {
        let data = Data(secret.utf8)
        guard !data.isEmpty, data.count <= 8192,
              !secret.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ProviderConfigurationError.invalidCredential
        }

        // Local macOS builds without a provisioning profile can still use the
        // file-based Keychain. A locked Keychain or other error must surface.
        let protectedStatus = write(data, id: id, dataProtection: true)
        let status = protectedStatus == errSecMissingEntitlement
            ? write(data, id: id, dataProtection: false)
            : protectedStatus
        guard status == errSecSuccess else { throw failure("save", status) }
    }

    func get(id: UUID) throws -> String? {
        let protectedResult = read(id: id, dataProtection: true)
        let result = protectedResult.status == errSecItemNotFound || protectedResult.status == errSecMissingEntitlement
            ? read(id: id, dataProtection: false)
            : protectedResult
        if result.status == errSecItemNotFound { return nil }
        guard result.status == errSecSuccess, let data = result.item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw failure("read", result.status)
        }
        return value
    }

    func remove(id: UUID) throws {
        let protectedStatus = SecItemDelete(query(id, dataProtection: true) as CFDictionary)
        guard protectedStatus == errSecSuccess || protectedStatus == errSecItemNotFound ||
                protectedStatus == errSecMissingEntitlement else {
            throw failure("delete", protectedStatus)
        }
        let status = SecItemDelete(query(id, dataProtection: false) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw failure("delete", status)
        }
    }

    private func write(_ data: Data, id: UUID, dataProtection: Bool) -> OSStatus {
        let query = query(id, dataProtection: dataProtection)
        let update = [kSecValueData: data] as CFDictionary
        let status = SecItemUpdate(query as CFDictionary, update)
        guard status == errSecItemNotFound else { return status }

        var attributes = query
        attributes[kSecValueData] = data
        if dataProtection {
            attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        return addStatus == errSecDuplicateItem ? SecItemUpdate(query as CFDictionary, update) : addStatus
    }

    private func read(id: UUID, dataProtection: Bool) -> (status: OSStatus, item: CFTypeRef?) {
        var query = query(id, dataProtection: dataProtection)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var output: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &output)
        return (status, output)
    }

    private func query(_ id: UUID, dataProtection: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id.uuidString
        ]
        if dataProtection { query[kSecUseDataProtectionKeychain] = true }
        return query
    }

    private func failure(_ operation: String, _ status: OSStatus) -> ProviderConfigurationError {
        logger.error("Keychain \(operation, privacy: .public) failed (status \(status, privacy: .public))")
        return .credentialUnavailable
    }
}
