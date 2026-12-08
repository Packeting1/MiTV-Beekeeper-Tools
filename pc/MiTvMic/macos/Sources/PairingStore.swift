import Foundation
import LocalAuthentication
import Security

struct PairingStore {
    private enum CredentialError: LocalizedError {
        case needsPairing
        case unavailable

        var errorDescription: String? {
            switch self {
            case .needsPairing:
                return "无法读取已保存的配对口令。请选择「重新配对」，再在电视上按「允许」。"
            case .unavailable:
                return "当前无法访问 Mac 钥匙串。请确认 Mac 已解锁；如果刚更新过应用，请重新配对。"
            }
        }
    }

    // File-based keychain ACL prompts can precede LocalAuthentication.
    private static let legacyInteractionDisabled = SecKeychainSetUserInteractionAllowed(false)
    private let defaults = UserDefaults.standard
    private let service = "local.mitvmic.mac.pairings"

    func displays() -> [SavedDisplay] {
        guard let data = defaults.data(forKey: "displays"),
              let displays = try? JSONDecoder().decode([SavedDisplay].self, from: data) else { return [] }
        return displays
    }

    func saveDisplays(_ displays: [SavedDisplay]) throws {
        defaults.set(try JSONEncoder().encode(displays), forKey: "displays")
    }

    func autoReconnect(for id: UUID) -> Bool {
        let ids = defaults.stringArray(forKey: "autoReconnectIDs") ?? []
        return ids.contains(id.uuidString)
    }

    func autoReconnectIDs() -> Set<UUID> {
        Set((defaults.stringArray(forKey: "autoReconnectIDs") ?? []).compactMap { UUID(uuidString: $0) })
    }

    func setAutoReconnect(_ on: Bool, for id: UUID) {
        var ids = Set(defaults.stringArray(forKey: "autoReconnectIDs") ?? [])
        if on { ids.insert(id.uuidString) } else { ids.remove(id.uuidString) }
        defaults.set(Array(ids), forKey: "autoReconnectIDs")
    }

    func credentials(for display: SavedDisplay) throws -> DisplayCredential {
        var query = try key(for: display.id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw CredentialError.needsPairing
        }
        try check(status, "读取配对口令")
        guard let data = result as? Data, let token = String(data: data, encoding: .ascii),
              MicProtocol.validToken(token) else { throw CredentialError.needsPairing }
        return DisplayCredential(display: display, token: token)
    }

    func saveToken(_ token: String, for id: UUID) throws {
        var item = try key(for: id)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrLabel as String] = "MiTvMic 电视配对"
        try check(SecItemAdd(item as CFDictionary, nil), "保存配对口令")
    }

    func deleteToken(for id: UUID) throws {
        let status = SecItemDelete(try key(for: id) as CFDictionary)
        if status != errSecItemNotFound { try check(status, "删除配对口令") }
    }

    private func key(for id: UUID) throws -> [String: Any] {
        try check(Self.legacyInteractionDisabled, "设置钥匙串访问")
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            throw CredentialError.unavailable
        }
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
            throw MicError.audio("\(operation)失败（\(reason)）")
        }
    }
}
