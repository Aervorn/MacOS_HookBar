import OSLog
import SwiftUI

@main
struct HookBarApp: App {
    @State private var preferences: AppPreferences
    @State private var store: AppStore
    @State private var icons = IconStore()
    @State private var updater = AppUpdater()

    init() {
        let preferences = AppPreferences()
        _preferences = State(initialValue: preferences)
        _store = State(initialValue: AppStore(preferences: preferences))
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView()
                .environment(store)
                .environment(icons)
                .environment(preferences)
                .environment(updater)
        } label: {
            MenuBarLabel()
                .environment(store)
                .environment(icons)
                .environment(preferences)
                // L'icône de la barre de menus existe dès le lancement (la fenêtre, seulement au premier clic)
                .task { start() }
        }
        .menuBarExtraStyle(.window)

        Window("Réglages de HookBar", id: SettingsView.windowID) {
            SettingsView()
                .environment(store)
                .environment(icons)
                .environment(preferences)
                .environment(updater)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("À propos de HookBar", id: AboutView.windowID) {
            AboutView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }

    private func start() {
        preferences.appearance.apply()
        NotificationManager.shared.start()
        icons.start()
        store.start()
    }
}

/// Icône de la barre de menus, avec le nombre de messages non lus.
struct MenuBarLabel: View {
    @Environment(AppStore.self) private var store
    @Environment(IconStore.self) private var icons
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        content
            // Réseau revenu : on réessaie les icônes de salon qui n'ont pas pu être téléchargées
            .onChange(of: store.connection) { _, connection in
                if connection == .connected { icons.retryFailed() }
            }
    }

    @ViewBuilder
    private var content: some View {
        let count = store.unreadCount
        if count > 0, preferences.colorUnreadCount {
            // Image non « template » : sinon macOS redessine toute l'étiquette en monochrome
            Image(nsImage: MenuBarImage.make(symbol: symbol(count: count),
                                             count: count,
                                             countColor: preferences.unreadCountColor))
                .renderingMode(.original)
        } else {
            HStack(spacing: 3) {
                Image(systemName: symbol(count: count))
                if count > 0 {
                    Text(verbatim: "\(count)")
                }
            }
        }
    }

    private func symbol(count: Int) -> String {
        switch store.connection {
        case .failed, .offline, .noToken: "bell.slash"
        default: count > 0 ? "bell.badge" : "bell"
        }
    }
}

private let windowLog = Logger(subsystem: "io.github.aervorn.hookbar", category: "fenetres")

/// Ouvre une fenêtre de l'app et la passe au premier plan (l'app n'a pas d'icône dans le Dock).
///
/// Une app de barre de menus peut se croire active alors que macOS a gardé une autre app au premier
/// plan (juste après son lancement, par exemple). La fenêtre reste alors dessinée comme inactive,
/// boutons et interrupteurs gris, même après un clic dessus. On part donc toujours d'un état inactif,
/// pour obtenir une vraie activation une fois la fenêtre ouverte.
@MainActor
func bringToFront(_ openWindow: OpenWindowAction, id: String) {
    let start = activationState(window: nil)
    let wasActive = NSApp.isActive
    if wasActive { NSApp.deactivate() }
    openWindow(id: id)

    Task { @MainActor in
        // Laisse la désactivation se faire (200 ms au plus)
        for _ in 0..<10 where wasActive && NSApp.isActive {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        var settled = 0
        var mismatch = 0
        var shown = false
        // Toutes les 50 ms, pendant 2 s au plus
        for attempt in 1...40 {
            // La fenêtre n'est pas forcément créée tout de suite
            if let window = appWindow(id: id) {
                if !shown {
                    window.orderFrontRegardless()
                    shown = true
                } else if !window.isVisible {
                    return // refermée entre-temps
                }

                if !NSApp.isActive {
                    settled = 0
                    // Pas `activate()` : ce n'est qu'une demande, que macOS ignore souvent dans ce cas
                    NSApp.activate(ignoringOtherApps: true)
                } else if !isFrontmost {
                    // L'app se croit active, mais pas macOS : on recommence si ça dure
                    settled = 0
                    mismatch += 1
                    if mismatch.isMultiple(of: 5) { NSApp.deactivate() }
                } else if !window.isKeyWindow || !window.isMainWindow {
                    settled = 0
                    window.makeKeyAndOrderFront(nil)
                    window.makeMain()
                } else {
                    // La fenêtre de la barre de menus peut reprendre le focus en se fermant :
                    // on ne s'arrête que si l'état tient.
                    settled += 1
                    if settled == 4 {
                        windowLog.notice("\(id, privacy: .public) : active après \(attempt) essais, au départ : \(start, privacy: .public)")
                        return
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let end = activationState(window: appWindow(id: id))
        windowLog.error("\(id, privacy: .public) : pas activée, au départ : \(start, privacy: .public), à la fin : \(end, privacy: .public)")
    }
}

/// SwiftUI reprend l'identifiant de la scène dans celui de la fenêtre.
@MainActor
private func appWindow(id: String) -> NSWindow? {
    NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(id) == true }
}

/// L'app est au premier plan pour macOS (`NSApp.isActive` ne dit que ce que l'app croit).
private var isFrontmost: Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
}

/// Résumé pour le journal.
@MainActor
private func activationState(window: NSWindow?) -> String {
    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "aucune"
    var state = "active \(NSApp.isActive), premier plan \(front)"
    if let window { state += ", clavier \(window.isKeyWindow), principale \(window.isMainWindow)" }
    return state
}
