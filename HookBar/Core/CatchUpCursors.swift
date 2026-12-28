import Foundation

/// Position de lecture de chaque salon : tous les messages jusqu'à elle ont bien été reçus.
///
/// Après une coupure, un message reçu en direct ne doit pas faire avancer cette position tant que
/// les messages manqués n'ont pas été récupérés : sinon, ceux qui restent seraient perdus si le
/// rattrapage échoue ou si l'app est quittée entre-temps.
struct CatchUpCursors {
    /// Identifiant du dernier message acquis, par salon (enregistré sur le disque).
    private(set) var positions: [String: String]
    /// Salons dont le rattrapage n'est pas terminé.
    private var pending: Set<String> = []
    /// Dernier message reçu en direct pendant le rattrapage d'un salon.
    private var liveNewest: [String: String] = [:]

    init(positions: [String: String] = [:]) {
        self.positions = positions
    }

    func position(of channelId: String) -> String? { positions[channelId] }
    func isPending(_ channelId: String) -> Bool { pending.contains(channelId) }

    /// Nouvelle connexion : des messages ont pu être manqués dans tous les salons suivis.
    mutating func connectionOpened(followed: Set<String>) {
        pending.formUnion(followed)
        // Reçus avant la coupure : ils ne prouvent rien sur ce qui a suivi
        liveNewest = [:]
    }

    /// Point de départ d'un salon encore inconnu.
    mutating func startIfNeeded(_ channelId: String, at id: String) {
        if positions[channelId] == nil { positions[channelId] = id }
    }

    /// Repart d'un point précis et abandonne le rattrapage en cours.
    mutating func reset(_ channelId: String, to id: String) {
        positions[channelId] = id
        pending.remove(channelId)
        liveNewest[channelId] = nil
    }

    mutating func remove(_ channelId: String) {
        positions[channelId] = nil
        pending.remove(channelId)
        liveNewest[channelId] = nil
    }

    mutating func beginCatchUp(_ channelId: String) {
        pending.insert(channelId)
    }

    /// Message reçu en direct.
    mutating func received(_ messageId: String, in channelId: String) {
        if pending.contains(channelId) {
            liveNewest[channelId] = Snowflake.newest(liveNewest[channelId], messageId)
        } else {
            positions[channelId] = Snowflake.newest(positions[channelId], messageId)
        }
    }

    /// Une page de messages manqués a été récupérée, jusqu'à `messageId` compris.
    mutating func fetched(upTo messageId: String, in channelId: String) {
        positions[channelId] = Snowflake.newest(positions[channelId], messageId)
    }

    /// Tous les messages manqués ont été récupérés : ceux reçus en direct comptent de nouveau.
    mutating func finishCatchUp(_ channelId: String) {
        pending.remove(channelId)
        if let live = liveNewest.removeValue(forKey: channelId) {
            positions[channelId] = Snowflake.newest(positions[channelId], live)
        }
    }
}
