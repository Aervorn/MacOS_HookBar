import AppKit
import Foundation

/// État central de l'app : connexion à Discord, salons, réglages par salon et messages non lus.
@MainActor
@Observable
final class AppStore {
    enum Connection: Equatable {
        case noToken
        case connecting
        case connected
        case offline
        case failed(String)
    }

    private(set) var connection: Connection = .noToken
    private(set) var botName: String?
    private(set) var guilds: [Guild] = []
    private(set) var channels: [String: Channel] = [:]
    private(set) var prefs: [String: ChannelPrefs] = [:]
    /// Messages non lus, du plus récent au plus ancien.
    private(set) var unread: [StoredMessage] = []
    /// Messages marqués comme lus pendant que la fenêtre est ouverte : encore affichés, estompés,
    /// jusqu'à sa fermeture (pour ne pas faire disparaître un message qu'on vient de déplier).
    private(set) var recentlyRead: [StoredMessage] = []

    /// Position de lecture de chaque salon, et rattrapages en cours.
    @ObservationIgnored private var cursors = CatchUpCursors()
    /// Messages déjà traités pendant cette session (évite les doublons entre direct et rattrapage).
    @ObservationIgnored private var seenIds: Set<String> = []
    @ObservationIgnored private var botId: String?
    private var token: String?
    @ObservationIgnored private let gateway = DiscordGateway()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var catchUpTask: Task<Void, Never>?
    /// Rattrapages incomplets de suite : espace les nouveaux essais.
    @ObservationIgnored private var catchUpFailures = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private let preferences: AppPreferences

    init(preferences: AppPreferences) {
        self.preferences = preferences
    }

    // MARK: - Démarrage

    func start() {
        guard !started else { return }
        started = true

        let state = Persistence.load()
        guilds = state.guilds
        channels = Dictionary(state.channels.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        prefs = state.prefs
        cursors = CatchUpCursors(positions: state.lastSeen)
        // Un message dont le salon n'existe plus serait compté sans pouvoir être affiché
        unread = state.unread
            .filter { channels[$0.channelId] != nil }
            .sorted { Snowflake.value($0.id) > Snowflake.value($1.id) }
        botName = state.botName

        gateway.onState = { [weak self] state in self?.gatewayStateChanged(state) }
        gateway.onEvent = { [weak self] event in self?.handle(event) }

        // Sortie de veille : la connexion est sans doute morte, on la refait tout de suite.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.hasToken { self.gateway.reconnectNow() } else { self.connectWithSavedToken() }
            }
        }
        // L'enregistrement est différé d'une demi-seconde : ne pas perdre le dernier en quittant.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }

        connectWithSavedToken()
    }

    /// Lit le jeton dans le trousseau et se connecte. Le trousseau peut refuser l'accès au lancement
    /// (session à peine ouverte, autorisation refusée) : Actualiser et la sortie de veille réessaient.
    private func connectWithSavedToken() {
        token = try? Keychain.read(Keychain.Account.botToken)
        if let token { gateway.connect(token: token) }
    }

    var hasToken: Bool { token != nil }

    /// Enregistre le jeton (trousseau) et se reconnecte avec lui.
    /// Si le trousseau refuse, rien ne change : l'ancien jeton reste enregistré et utilisé.
    func updateToken(_ newToken: String) throws {
        let trimmed = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        try Keychain.save(trimmed, account: Keychain.Account.botToken)
        token = trimmed.isEmpty ? nil : trimmed
        if let token {
            gateway.connect(token: token)
        } else {
            gateway.stop()
            connection = .noToken
        }
    }

    func refresh() {
        switch connection {
        case .connected: catchUp()
        case .noToken: connectWithSavedToken()
        default:
            if let token { gateway.connect(token: token) }
        }
    }

    private func gatewayStateChanged(_ state: DiscordGateway.State) {
        switch state {
        case .connecting: connection = .connecting
        case .connected: connection = .connected
        case .unreachable: connection = .offline
        case .disconnected: connection = token == nil ? .noToken : .offline
        case .failed(let message): connection = .failed(message)
        }
    }

    // MARK: - Événements du Gateway

    private func handle(_ event: DiscordGateway.Event) {
        switch event {
        case .ready(let ready):
            // Un rattrapage lancé avant la coupure ne couvre pas ce qui a suivi : on le refait.
            catchUpTask?.cancel()
            catchUpFailures = 0
            cursors.connectionOpened(followed: Set(prefs.filter { $0.value.followed }.keys))
            botId = ready.user.id
            botName = ready.user.displayName
            // Serveurs que le bot a quittés pendant que l'app était fermée ou déconnectée
            if let current = ready.guilds.map({ Set($0.map(\.id)) }) {
                let known = Set(guilds.map(\.id)).union(channels.values.map(\.guildId))
                for id in known.subtracting(current) { removeGuild(id) }
            }
            scheduleSave()
            scheduleCatchUp()

        case .guildCreate(let payload):
            guard payload.unavailable != true else { return }
            let guild = Guild(id: payload.id, name: payload.name ?? payload.id, iconHash: payload.icon)
            if let index = guilds.firstIndex(where: { $0.id == guild.id }) {
                guilds[index] = guild
            } else {
                guilds.append(guild)
            }
            if let list = payload.channels {
                // La liste reçue est complète : les salons absents ont été supprimés.
                let received = Set(list.map(\.id))
                for (id, channel) in channels where channel.guildId == guild.id && !received.contains(id) {
                    removeChannel(id)
                }
                let firstRun = prefs.isEmpty
                for item in list { upsert(item.channel(guildId: guild.id), firstRun: firstRun) }
                scheduleCatchUp()
            }
            scheduleSave()

        case .guildDelete(let id):
            removeGuild(id)
            scheduleSave()

        case .channelUpsert(let payload):
            guard let guildId = payload.guildId else { return }
            upsert(payload.channel(guildId: guildId), firstRun: false)
            scheduleSave()

        case .channelDelete(let id):
            removeChannel(id)
            scheduleSave()

        case .messageCreate(let payload):
            ingest(payload, live: true)

        case .messageUpdate(let payload):
            if let index = unread.firstIndex(where: { $0.id == payload.id }) {
                unread[index] = payload.update(unread[index])
                scheduleSave()
            } else if let index = recentlyRead.firstIndex(where: { $0.id == payload.id }) {
                recentlyRead[index] = payload.update(recentlyRead[index])
            }

        case .messagesDelete(let ids):
            let deleted = Set(ids)
            unread.removeAll { deleted.contains($0.id) }
            recentlyRead.removeAll { deleted.contains($0.id) }
            NotificationManager.shared.remove(messageIds: ids)
            scheduleSave()
        }
    }

    private func removeGuild(_ id: String) {
        guilds.removeAll { $0.id == id }
        for (channelId, channel) in channels where channel.guildId == id { removeChannel(channelId) }
    }

    /// Oublie un salon et ses messages, qui resteraient sinon comptés sans pouvoir être affichés.
    /// Ses réglages sont gardés, au cas où le bot y retrouverait l'accès.
    private func removeChannel(_ id: String) {
        discardMessages(channelId: id)
        channels[id] = nil
        cursors.remove(id)
    }

    /// Retire les messages d'un salon et leurs bannières.
    private func discardMessages(channelId: String) {
        let ids = unread.filter { $0.channelId == channelId }.map(\.id)
        unread.removeAll { $0.channelId == channelId }
        recentlyRead.removeAll { $0.channelId == channelId }
        NotificationManager.shared.remove(messageIds: ids, summariesOf: [channelId])
    }

    private func upsert(_ received: Channel, firstRun: Bool) {
        var channel = received
        channel.lastMessageId = Snowflake.newest(channel.lastMessageId, channels[channel.id]?.lastMessageId)
        channels[channel.id] = channel
        guard channel.isText else { return }
        if prefs[channel.id] == nil {
            // Premier lancement : tous les salons sont suivis ; ensuite, selon le réglage.
            let follow = firstRun || preferences.autoFollowNewChannels
            prefs[channel.id] = ChannelPrefs(followed: follow, banner: false, icon: .auto)
        }
        // Point de départ d'un salon suivi : son dernier message (pas d'historique importé).
        cursors.startIfNeeded(channel.id, at: channel.lastMessageId ?? "0")
    }

    // MARK: - Messages

    /// Ajoute un message aux non lus. Renvoie le message s'il est nouveau, sinon nil.
    @discardableResult
    private func ingest(_ payload: MessagePayload, live: Bool) -> StoredMessage? {
        guard let channel = channels[payload.channelId] else { return nil }
        if live { cursors.received(payload.id, in: channel.id) }
        channels[channel.id]?.lastMessageId = Snowflake.newest(channel.lastMessageId, payload.id)
        guard prefs[channel.id]?.followed == true, !payload.isSystem else { return nil }

        let message = payload.stored(guildId: channel.guildId)
        guard message.authorId != botId,
              seenIds.insert(message.id).inserted,
              !unread.contains(where: { $0.id == message.id }),
              !recentlyRead.contains(where: { $0.id == message.id }) else { return nil }

        let index = unread.firstIndex { Snowflake.value($0.id) < Snowflake.value(message.id) } ?? unread.endIndex
        unread.insert(message, at: index)
        scheduleSave()

        if live, prefs[channel.id]?.banner == true {
            NotificationManager.shared.post(message: message, channelName: channel.name)
        }
        return message
    }

    /// Rattrape les messages arrivés pendant une coupure (veille, réseau, app fermée).
    /// `only` : seulement ces salons (nouvel essai) ; nil = tous les salons suivis.
    func catchUp(only: Set<String>? = nil) {
        catchUpTask?.cancel()
        guard let token else { return }
        let targets = channels.values
            .filter { $0.isText && prefs[$0.id]?.followed == true && only?.contains($0.id) ?? true }
            .map(\.id)
        for channelId in targets { cursors.beginCatchUp(channelId) }
        let rest = DiscordREST(token: token)
        catchUpTask = Task { [weak self] in
            var failed: Set<String> = []
            for channelId in targets {
                guard let self, !Task.isCancelled else { return }
                let done = await self.catchUpChannel(channelId, rest: rest)
                if !done { failed.insert(channelId) }
            }
            guard let self, !Task.isCancelled else { return }
            guard !failed.isEmpty else {
                self.catchUpFailures = 0
                return
            }
            // Nouvel essai de plus en plus espacé : 30 s, 1 min, 2 min… jusqu'à 15 min.
            // Déconnecté, inutile : la reconnexion relancera un rattrapage complet.
            let delay = min(900, 30 * pow(2, Double(self.catchUpFailures)))
            self.catchUpFailures += 1
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, self.connection == .connected else { return }
            self.catchUp(only: failed)
        }
    }

    /// Récupère tous les messages manqués d'un salon, page par page. Renvoie faux s'il faut réessayer.
    private func catchUpChannel(_ channelId: String, rest: DiscordREST) async -> Bool {
        var added: [StoredMessage] = []
        defer { notifyCaughtUp(added, channelId: channelId) }

        while let after = cursors.position(of: channelId), cursors.isPending(channelId) {
            do {
                let page = try await rest.messages(channelId: channelId, after: after)
                // Pendant l'attente : nouvelle connexion, salon supprimé, ou suivi modifié
                guard !Task.isCancelled else { return false }
                guard cursors.isPending(channelId), cursors.position(of: channelId) == after else { return true }

                added += page.messages.compactMap { ingest($0, live: false) }
                if let newest = page.messages.last?.id { cursors.fetched(upTo: newest, in: channelId) }
                scheduleSave()
                if !page.isFull || cursors.position(of: channelId) == after {
                    cursors.finishCatchUp(channelId)
                }
            } catch DiscordREST.Failure.http(let status) where status == 403 || status == 404 {
                // Le bot ne peut pas lire l'historique de ce salon : réessayer n'y changerait rien
                cursors.finishCatchUp(channelId)
            } catch {
                return false
            }
        }
        return true
    }

    private func scheduleCatchUp() {
        // Plusieurs GUILD_CREATE arrivent à la suite : un seul rattrapage, une fois la liste à jour.
        catchUpTask?.cancel()
        catchUpTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.catchUp()
        }
    }

    private func notifyCaughtUp(_ messages: [StoredMessage], channelId: String) {
        guard let channel = channels[channelId], prefs[channelId]?.banner == true, !messages.isEmpty else { return }
        if messages.count <= 3 {
            for message in messages { NotificationManager.shared.post(message: message, channelName: channel.name) }
        } else {
            NotificationManager.shared.postSummary(count: messages.count, channelId: channelId, channelName: channel.name)
        }
    }

    // MARK: - Lecture

    var unreadCount: Int { unread.count }

    func unreadCount(channelId: String) -> Int {
        unread.reduce(0) { $0 + ($1.channelId == channelId ? 1 : 0) }
    }

    func isRead(_ message: StoredMessage) -> Bool {
        recentlyRead.contains { $0.id == message.id }
    }

    /// Messages affichés pour un salon (non lus et lus à l'instant), du plus récent au plus ancien.
    func displayedMessages(channelId: String?) -> [StoredMessage] {
        (unread + recentlyRead)
            .filter { channelId == nil || $0.channelId == channelId }
            .sorted { Snowflake.value($0.id) > Snowflake.value($1.id) }
    }

    /// Salons à afficher dans la barre latérale, dans l'ordre de Discord.
    var displayedChannels: [Channel] {
        let ids = Set((unread + recentlyRead).map(\.channelId))
        let guildOrder = Dictionary(guilds.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { channels[$0] }.sorted { a, b in
            let ga = guildOrder[a.guildId] ?? 0, gb = guildOrder[b.guildId] ?? 0
            if ga != gb { return ga < gb }
            let ca = channels[a.parentId ?? ""]?.position ?? -1, cb = channels[b.parentId ?? ""]?.position ?? -1
            if ca != cb { return ca < cb }
            return (a.position, a.id) < (b.position, b.id)
        }
    }

    /// Marque un message comme lu. `keepVisible` : il reste affiché, estompé, jusqu'à la fermeture de la fenêtre.
    func markRead(_ message: StoredMessage, keepVisible: Bool) {
        guard let index = unread.firstIndex(where: { $0.id == message.id }) else { return }
        let removed = unread.remove(at: index)
        if keepVisible { recentlyRead.append(removed) }
        let channelDone = !unread.contains { $0.channelId == message.channelId }
        NotificationManager.shared.remove(messageIds: [message.id],
                                          summariesOf: channelDone ? [message.channelId] : [])
        scheduleSave()
    }

    /// Remet un message lu à l'instant dans les non lus.
    func markUnread(_ message: StoredMessage) {
        guard let index = recentlyRead.firstIndex(where: { $0.id == message.id }) else { return }
        let restored = recentlyRead.remove(at: index)
        let position = unread.firstIndex { Snowflake.value($0.id) < Snowflake.value(restored.id) } ?? unread.endIndex
        unread.insert(restored, at: position)
        scheduleSave()
    }

    func markChannelRead(_ channelId: String) {
        discardMessages(channelId: channelId)
        scheduleSave()
    }

    func markAllRead() {
        NotificationManager.shared.remove(messageIds: unread.map(\.id), summariesOf: Array(channels.keys))
        unread.removeAll()
        recentlyRead.removeAll()
        scheduleSave()
    }

    /// À la fermeture de la fenêtre : les messages lus disparaissent pour de bon.
    func flushRecentlyRead() {
        guard !recentlyRead.isEmpty else { return }
        recentlyRead.removeAll()
    }

    // MARK: - Réglages des salons

    func setFollowed(_ followed: Bool, channelId: String) {
        var current = prefs[channelId] ?? .new
        current.followed = followed
        prefs[channelId] = current
        if followed {
            // On repart de maintenant, sans importer l'historique du salon (même hors ligne,
            // quand le dernier message connu date de la connexion précédente).
            let latest = Snowflake.newest(cursors.position(of: channelId), channels[channelId]?.lastMessageId)
            let now = Snowflake.id(at: Date())
            cursors.reset(channelId, to: Snowflake.newest(latest, now) ?? now)
        } else {
            cursors.finishCatchUp(channelId)
            discardMessages(channelId: channelId)
        }
        scheduleSave()
    }

    func setBanner(_ banner: Bool, channelId: String) {
        var current = prefs[channelId] ?? .new
        current.banner = banner
        prefs[channelId] = current
        if banner { NotificationManager.shared.requestAuthorization() }
        scheduleSave()
    }

    func setIcon(_ icon: ChannelIcon, channelId: String) {
        var current = prefs[channelId] ?? .new
        current.icon = icon
        prefs[channelId] = current
        scheduleSave()
    }

    func icon(for channelId: String) -> ChannelIcon {
        prefs[channelId]?.icon ?? .auto
    }

    struct ChannelGroup: Identifiable {
        let category: Channel?
        let channels: [Channel]
        var id: String { category?.id ?? "" }
    }

    /// Salons textuels d'un serveur, regroupés par catégorie, dans l'ordre de Discord.
    func textChannels(guildId: String) -> [ChannelGroup] {
        let all = channels.values.filter { $0.guildId == guildId }
        let categories = all.filter(\.isCategory).sorted { ($0.position, $0.id) < ($1.position, $1.id) }
        let texts = all.filter(\.isText).sorted { ($0.position, $0.id) < ($1.position, $1.id) }
        var groups: [ChannelGroup] = []
        let loose = texts.filter { $0.parentId == nil || channels[$0.parentId!] == nil }
        if !loose.isEmpty { groups.append(ChannelGroup(category: nil, channels: loose)) }
        for category in categories {
            let children = texts.filter { $0.parentId == category.id }
            if !children.isEmpty { groups.append(ChannelGroup(category: category, channels: children)) }
        }
        return groups
    }

    // MARK: - Enregistrement

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveNow()
        }
    }

    func saveNow() {
        let state = PersistedState(guilds: guilds, channels: Array(channels.values), prefs: prefs,
                                   lastSeen: cursors.positions, unread: unread,
                                   botName: botName)
        Persistence.save(state)
    }
}
