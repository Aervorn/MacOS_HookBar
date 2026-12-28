import Foundation

/// Appels à l'API REST de Discord : seulement pour rattraper les messages manqués.
struct DiscordREST {
    enum Failure: Error {
        case http(Int)
    }

    /// Une page de messages, du plus ancien au plus récent.
    struct Page {
        let messages: [MessagePayload]
        /// Page pleine : il reste peut-être des messages après.
        let isFull: Bool
    }

    let token: String
    private static let base = URL(string: "https://discord.com/api/v10")!
    /// Maximum accepté par Discord.
    private static let pageSize = 100
    private static let maxAttempts = 4
    /// Format demandé par Discord aux bots.
    private static let userAgent: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return "DiscordBot (https://github.com/Aervorn/MacOS_HookBar, \(version))"
    }()

    /// Premiers messages d'un salon postés après `after`.
    func messages(channelId: String, after: String) async throws -> Page {
        var components = URLComponents(url: Self.base.appendingPathComponent("channels/\(channelId)/messages"),
                                       resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "after", value: after),
            URLQueryItem(name: "limit", value: String(Self.pageSize)),
        ]
        let data = try await get(components.url!)
        let list = try JSONDecoder.discord.decode(LossyList<MessagePayload>.self, from: data)
        return Page(messages: list.elements.sorted { Snowflake.value($0.id) < Snowflake.value($1.id) },
                    isFull: list.receivedCount >= Self.pageSize)
    }

    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Bot \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        var attempt = 1
        while true {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429, attempt < Self.maxAttempts {
                // Limite de débit : Discord indique combien de secondes attendre
                struct RateLimit: Decodable { let retryAfter: Double }
                let wait = (try? JSONDecoder.discord.decode(RateLimit.self, from: data).retryAfter) ?? 1
                // Attente trop longue : l'échec déclenchera un nouvel essai plus tard
                guard wait <= 30 else { throw Failure.http(status) }
                try await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
                attempt += 1
                continue
            }
            guard (200..<300).contains(status) else { throw Failure.http(status) }
            return data
        }
    }
}
