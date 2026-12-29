import Foundation
import Security

/// Stockage du jeton du bot dans le trousseau macOS.
///
/// Avec la signature locale (« Sign to Run Locally »), macOS peut redemander l'autorisation
/// d'accès au trousseau après une recompilation : il suffit de cliquer sur « Toujours autoriser ».
enum Keychain {
    private static let service = "io.github.aervorn.hookbar"

    enum Account {
        static let botToken = "discord-bot-token"
    }

    /// Ancien nom de l'app (Discordify, version de développement).
    private static let legacyService = "io.github.aervorn.discordify"

    /// Renvoie nil si rien n'est enregistré ; lève `KeychainFailure` si le trousseau refuse la lecture.
    static func read(_ account: String) throws -> String? {
        if let value = try read(account, service: service) { return value }
        // Jeton enregistré sous l'ancien nom : on le reprend sous le nouveau.
        guard let legacy = try read(account, service: legacyService) else { return nil }
        // Pas grave si la copie échoue : l'original reste en place, on réessaiera au prochain lancement.
        try? save(legacy, account: account)
        return legacy
    }

    private static func read(_ account: String, service: String) throws -> String? {
        var query = item(account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        guard let data = result as? Data else { return nil }
        let value = String(data: data, encoding: .utf8)
        return value?.isEmpty == true ? nil : value
    }

    /// Enregistre la valeur, ou l'efface si elle est vide. En cas d'échec, l'ancienne valeur est gardée.
    static func save(_ value: String, account: String) throws {
        let query = item(account, service: service)
        let writer = SecretWriter(
            update: { SecItemUpdate(query as CFDictionary, [kSecValueData as String: $0] as CFDictionary) },
            add: { SecItemAdd(query.merging([kSecValueData as String: $0]) { $1 } as CFDictionary, nil) },
            delete: { SecItemDelete(query as CFDictionary) }
        )
        try writer.save(value)
    }

    private static func item(_ account: String, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
