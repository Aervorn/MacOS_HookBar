import SwiftUI

/// Fenêtre des Réglages : bot, salons suivis, comportement et apparence.
struct SettingsView: View {
    static let windowID = "settings"
    static let developerPortalURL = URL(string: "https://discord.com/developers/applications")!

    @Environment(AppStore.self) private var store
    @Environment(IconStore.self) private var icons
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppUpdater.self) private var updater

    @State private var token = ""
    /// Échec du trousseau à afficher sous le jeton.
    @State private var tokenError: LocalizedStringResource?
    /// Le trousseau a refusé la lecture : le champ est vide alors qu'un jeton est peut-être enregistré.
    @State private var tokenUnreadable = false
    @State private var pickingIcon: Channel?

    var body: some View {
        @Bindable var preferences = preferences
        Form {
            botSection

            if store.guilds.isEmpty {
                Section("Salons") {
                    Text("Les salons de ton serveur apparaîtront ici une fois le bot connecté.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(store.guilds) { guild in
                    channelsSection(guild)
                }
            }

            Section("Comportement") {
                Toggle("Marquer comme lu en cliquant sur un message", isOn: $preferences.markReadOnClick)
                Toggle("Suivre automatiquement les nouveaux salons", isOn: $preferences.autoFollowNewChannels)
                Toggle("Ouvrir HookBar à l'ouverture de session", isOn: $preferences.launchAtLogin)
            }

            Section("Apparence") {
                Picker("Thème", selection: $preferences.appearance) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Picker("Langue", selection: $preferences.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                Toggle("Nombre de non-lus en couleur dans la barre de menus", isOn: $preferences.colorUnreadCount)
                if preferences.colorUnreadCount {
                    ColorPicker("Couleur du nombre", selection: unreadColorBinding, supportsOpacity: false)
                    if preferences.unreadCountColor != AppPreferences.defaultUnreadCountColor {
                        Button("Revenir à la couleur par défaut") {
                            preferences.unreadCountColor = AppPreferences.defaultUnreadCountColor
                        }
                    }
                }
                if preferences.language != preferences.launchLanguage {
                    HStack {
                        Text("La nouvelle langue s'appliquera au prochain lancement.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Relancer") {
                            // La nouvelle instance lit le fichier avant que celle-ci ne soit quittée
                            store.saveNow()
                            preferences.relaunch()
                        }
                    }
                }
            }

            updatesSection

            Section("Données") {
                HStack {
                    Button("Tout marquer comme lu") { store.markAllRead() }
                        .disabled(store.unreadCount == 0)
                    Button("Vider le cache des icônes") { icons.clearCache() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 660)
        .sheet(item: $pickingIcon) { channel in
            IconPicker(channel: channel)
                .environment(store)
                .environment(icons)
        }
        .onAppear { loadToken() }
    }

    // MARK: - Apparence

    /// Le sélecteur travaille avec une `Color`, la préférence est un entier 0xRRGGBB.
    private var unreadColorBinding: Binding<Color> {
        Binding(
            get: { Color(rgb: preferences.unreadCountColor) },
            set: { color in
                guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                // Bornage : un écran à large gamut peut donner des composantes hors de 0…1
                func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
                preferences.unreadCountColor = byte(srgb.redComponent) << 16
                    | byte(srgb.greenComponent) << 8
                    | byte(srgb.blueComponent)
            }
        )
    }

    // MARK: - Mises à jour

    /// Mêmes éléments, même ordre et mêmes textes que le panneau `UpdateSettings` d'aervorn-ui.
    private var updatesSection: some View {
        Section("Mises à jour") {
            LabeledContent {
                Group {
                    if updater.availableVersion != nil {
                        Button("Voir la mise à jour") { updater.checkForUpdates() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Rechercher maintenant") { updater.checkForUpdates() }
                    }
                }
                .disabled(!updater.canCheckForUpdates)
            } label: {
                Text("Version \(updater.currentVersion)")
                    .textSelection(.enabled)
            }
            Toggle("Rechercher automatiquement les mises à jour", isOn: Binding(
                get: { updater.automaticallyChecksForUpdates },
                set: { updater.automaticallyChecksForUpdates = $0 }
            ))
            .disabled(!updater.isEnabled)
            Group {
                if let date = updater.lastCheck {
                    Text("Dernière recherche : \(date.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("Aucune recherche pour l'instant.")
                }
                if updater.isEnabled {
                    Text("HookBar cherche une nouvelle version à chaque lancement, puis toutes les 24 heures. Rien ne s'installe sans ton accord, et la signature de chaque mise à jour est vérifiée avant l'installation.")
                } else {
                    Text("Désactivées en développement.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Bot

    private func loadToken() {
        do {
            token = try Keychain.read(Keychain.Account.botToken) ?? ""
            tokenUnreadable = false
            tokenError = nil
        } catch {
            token = ""
            tokenUnreadable = true
            tokenError = "Impossible de lire le jeton dans le trousseau : \(error.localizedDescription)"
        }
    }

    /// Un champ vide efface le jeton : seulement s'il y en a un, et si on a pu l'afficher.
    private var canSaveToken: Bool {
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (store.hasToken && !tokenUnreadable)
    }

    private func saveToken() {
        guard canSaveToken else { return }
        do {
            try store.updateToken(token)
            tokenUnreadable = false
            tokenError = nil
        } catch {
            tokenError = "Le trousseau a refusé la modification, rien n'a changé : \(error.localizedDescription)"
        }
    }

    private var botSection: some View {
        Section {
            SecureField("Jeton du bot", text: $token, prompt: Text("Colle le jeton de ton bot"))
                .onSubmit { saveToken() }
            if let tokenError {
                Label {
                    Text(tokenError)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout)
            }
            HStack {
                connectionStatus
                Spacer()
                Button("Enregistrer et se connecter") { saveToken() }
                    .disabled(!canSaveToken)
            }
        } header: {
            Text("Bot Discord")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Le jeton reste dans le trousseau de ton Mac. Dans l'onglet Bot du portail développeur, active « Message Content Intent » et invite le bot sur ton serveur.")
                Link("Ouvrir le portail développeur Discord", destination: Self.developerPortalURL)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var connectionStatus: some View {
        switch store.connection {
        case .connected:
            Label {
                if let name = store.botName {
                    Text("Connecté : \(name)")
                } else {
                    Text("Connecté")
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .connecting:
            Label("Connexion…", systemImage: "arrow.triangle.2.circlepath")
                .foregroundStyle(.secondary)
        case .offline:
            Label("Déconnecté", systemImage: "wifi.slash")
                .foregroundStyle(.secondary)
        case .noToken:
            Label("Aucun jeton", systemImage: "key")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label {
                Text(verbatim: message)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.callout)
        }
    }

    // MARK: - Salons

    private func channelsSection(_ guild: Guild) -> some View {
        Section {
            ForEach(store.textChannels(guildId: guild.id)) { group in
                if let category = group.category {
                    Text(verbatim: category.name.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                ForEach(group.channels) { channel in
                    channelRow(channel)
                }
            }
        } header: {
            HStack {
                Text(verbatim: guild.name)
                Spacer()
                Text("Bannière")
                    .frame(width: 60)
                Text("Suivi")
                    .frame(width: 44)
            }
        } footer: {
            Text("Clique sur une icône pour la changer. Les bannières macOS ne concernent que les salons cochés.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func channelRow(_ channel: Channel) -> some View {
        let prefs = store.prefs[channel.id] ?? .new
        return HStack(spacing: 10) {
            Button {
                pickingIcon = channel
            } label: {
                ChannelIconView(channelId: channel.id, channelName: channel.name, size: 22)
            }
            .buttonStyle(.plain)
            .help(Text("Changer l'icône"))

            Text(verbatim: "#\(channel.name)")
                .foregroundStyle(prefs.followed ? .primary : .secondary)
            Spacer()

            Toggle(isOn: Binding(get: { prefs.banner },
                                 set: { store.setBanner($0, channelId: channel.id) })) {
                Image(systemName: prefs.banner ? "bell.fill" : "bell.slash")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .disabled(!prefs.followed)
            .frame(width: 60)
            .help(Text("Bannière macOS pour chaque nouveau message"))

            Toggle("Suivi", isOn: Binding(get: { prefs.followed },
                                          set: { store.setFollowed($0, channelId: channel.id) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 44)
        }
    }
}
