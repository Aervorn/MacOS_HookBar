import Foundation
import Security

/// Refus du trousseau, avec l'explication de macOS (dans la langue de l'app).
struct KeychainFailure: LocalizedError, Equatable {
    let status: OSStatus

    var errorDescription: String? {
        SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
    }
}

/// Enregistre un secret sans jamais perdre l'ancien : il est remplacé sur place, en une seule opération,
/// et jamais effacé avant. Si le trousseau refuse, l'ancien reste donc intact.
///
/// Les accès au trousseau sont fournis par `Keychain` : les tests les remplacent par un faux trousseau.
struct SecretWriter {
    let update: (Data) -> OSStatus
    let add: (Data) -> OSStatus
    let delete: () -> OSStatus

    /// Une valeur vide efface le secret.
    func save(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var status: OSStatus
        if trimmed.isEmpty {
            status = delete()
            if status == errSecItemNotFound { status = errSecSuccess }
        } else {
            let data = Data(trimmed.utf8)
            status = update(data)
            if status == errSecItemNotFound { status = add(data) }
        }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
    }
}
