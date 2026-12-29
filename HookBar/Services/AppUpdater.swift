import AppKit
import Combine
import Foundation
import Observation
import OSLog
import Sparkle

private let updateLog = Logger(subsystem: "io.github.aervorn.hookbar", category: "mises-a-jour")

/// Mises à jour par Sparkle, avec le même comportement et les mêmes textes que les autres apps Aervorn
/// (la référence est la section « Mises à jour » de DESIGN.md, dans aervorn-ui).
///
/// Recherche à chaque lancement, puis toutes les 24 h (`SUScheduledCheckInterval`), avec un nouvel essai
/// une heure après un échec (Sparkle seul attendrait 24 h). Une version trouvée est seulement signalée
/// dans l'app : la fenêtre de Sparkle ne s'ouvre qu'à la demande.
///
/// Le flux des versions (`appcast.xml`, à la racine du dépôt) est indiqué par `SUFeedURL` ;
/// chaque DMG est signé avec la clé EdDSA dont la partie publique est `SUPublicEDKey`
/// (voir scripts/make-dmg.sh). Une mise à jour mal signée est refusée.
///
/// Désactivé en Debug : un build lancé depuis Xcode ne doit pas se remplacer par la version publiée.
@MainActor
@Observable
final class AppUpdater {
    private(set) var canCheckForUpdates = false
    /// Version trouvée, ni installée ni ignorée : signalée dans le menu ⚙ et dans les Réglages.
    private(set) var availableVersion: String?
    private(set) var lastCheck: Date?

    var automaticallyChecksForUpdates: Bool {
        didSet {
            guard automaticallyChecksForUpdates != oldValue else { return }
            controller?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    /// Sparkle ne retient pas son délégué : c'est à nous de le garder.
    @ObservationIgnored private let delegate: UpdaterDelegate
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    /// Nouvel essai prévu après une recherche qui a échoué.
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    private static let retryDelay: Duration = .seconds(3600)

    static var isEnabledByDefault: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    var isEnabled: Bool { controller != nil }

    init(enabled: Bool? = nil) {
        let enabled = enabled ?? Self.isEnabledByDefault
        let delegate = UpdaterDelegate()
        let controller = enabled
            ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: delegate)
            : nil
        self.delegate = delegate
        self.controller = controller
        automaticallyChecksForUpdates = controller?.updater.automaticallyChecksForUpdates ?? false
        delegate.onAvailableVersion = { [weak self] version in self?.availableVersion = version }
        delegate.onCycleFinished = { [weak self] error in self?.cycleFinished(error: error) }

        guard let updater = controller?.updater else { return }
        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated { self?.canCheckForUpdates = value }
            }
            .store(in: &cancellables)
        updater.publisher(for: \.lastUpdateCheckDate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated { self?.lastCheck = value }
            }
            .store(in: &cancellables)

        // Tout de suite après le démarrage : Sparkle n'a pas encore lancé son propre cycle.
        // Il le reprend à la fin de cette recherche, avec la suivante 24 h plus tard.
        if automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
    }

    /// Fin d'une recherche, automatique ou non. Après un échec, on en relance une au bout d'une heure
    /// (veille du Mac comprise) ; après une réussite, l'essai prévu n'a plus lieu d'être.
    private func cycleFinished(error: Error?) {
        retryTask?.cancel()
        retryTask = nil
        guard let error else { return }
        updateLog.notice("Recherche échouée, nouvel essai dans une heure : \(error.localizedDescription, privacy: .public)")
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.retryDelay)
            guard !Task.isCancelled, let self, self.automaticallyChecksForUpdates,
                  let updater = self.controller?.updater, !updater.sessionInProgress else { return }
            updater.checkForUpdatesInBackground()
        }
    }

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    /// Cherche une version, ou ouvre la fenêtre de Sparkle sur celle déjà trouvée.
    /// HookBar n'a pas d'icône dans le Dock : on la passe au premier plan pour que cette fenêtre se voie.
    func checkForUpdates() {
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }
}

/// Rappels discrets de Sparkle : une recherche automatique n'ouvre jamais de fenêtre.
/// https://sparkle-project.org/documentation/gentle-reminders
@MainActor
private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    /// Version à signaler, ou nil s'il n'y a plus rien à signaler.
    var onAvailableVersion: ((String?) -> Void)?
    /// Fin d'une recherche, avec l'erreur si elle a échoué.
    var onCycleFinished: ((Error?) -> Void)?

    // MARK: SPUStandardUserDriverDelegate (toujours appelé sur le fil principal)

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    /// Une version va être proposée : par nous (recherche automatique) ou par la fenêtre de Sparkle (clic).
    /// Dans les deux cas elle reste signalée, même si la fenêtre est ensuite simplement fermée.
    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        let version = update.displayVersionString
        MainActor.assumeIsolated { onAvailableVersion?(version) }
    }

    // MARK: SPUUpdaterDelegate

    /// « Ignorer cette version » : plus rien à signaler. « Me le rappeler plus tard » ne change rien,
    /// et une installation relance l'app, qui repart sans rien de signalé.
    @objc(updater:userDidMakeChoice:forUpdate:state:)
    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip { onAvailableVersion?(nil) }
    }

    /// Recherche réussie, sans version à proposer (celle signalée a pu être retirée).
    /// Une recherche qui échoue ne passe pas par ici : la version reste signalée.
    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        onAvailableVersion?(nil)
    }

    @objc(updater:didFinishUpdateCycleForUpdateCheck:error:)
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // Pour Sparkle, « aucune mise à jour » et une installation annulée sont aussi des erreurs
        let notFailures = [SUError.noUpdateError, .installationCanceledError, .installationAuthorizeLaterError]
            .map { Int($0.rawValue) }
        let failure = (error as NSError?).flatMap { notFailures.contains($0.code) ? nil : $0 }
        onCycleFinished?(failure)
    }
}
