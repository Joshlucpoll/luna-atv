import Foundation

/// Recently played Luna games, written by the app and read by the Top Shelf extension through App Group defaults.
struct RecentGame: Codable, Equatable {
    var title: String
    /// Luna page path, /game/<slug>/<id>; the app opens it inside Luna.
    var path: String
    /// Box art on Amazon's image CDN; tvOS fetches and caches it for the Top Shelf.
    var image: URL
}

enum RecentGames {
    static let group = "group.com.ST42.LunaTV"
    private static let key = "recentGames"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: group) }

    static func load() -> [RecentGame] {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode([RecentGame].self, from: $0) } ?? []
    }
    /// False when the App Group is unavailable. UserDefaults(suiteName:) quietly falls back to private storage
    /// without the entitlement, so check the group container instead.
    static func save(_ games: [RecentGame]) -> Bool {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil,
              let defaults, let data = try? JSONEncoder().encode(games) else { return false }
        defaults.set(data, forKey: key)
        return true
    }

    /// The one rule for game paths, shared with recent-games.js (keep the two in sync): /game/<slug>/<id>,
    /// letters, digits, - and _ only, so no "..", query or fragment can ride along.
    private static let gamePath = try! Regex("/game/[A-Za-z0-9_-]+/[A-Za-z0-9]+")
    static func isGamePath(_ path: String) -> Bool { path.count <= 200 && path.wholeMatch(of: gamePath) != nil }
    static func isArtURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return url.absoluteString.count <= 500 && url.scheme?.lowercased() == "https"
            && (host == "media-amazon.com" || host.hasSuffix(".media-amazon.com"))
    }

    /// Top Shelf actions come back to the app as lunatv://open?path=/game/...
    static func actionURL(_ game: RecentGame) -> URL? {
        var c = URLComponents(string: "lunatv://open")
        c?.queryItems = [URLQueryItem(name: "path", value: game.path)]
        return c?.url
    }
    static func lunaURL(fromAction url: URL) -> URL? {
        guard url.scheme?.lowercased() == "lunatv", url.host?.lowercased() == "open",
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value,
              isGamePath(path) else { return nil }
        return URL(string: "https://luna.amazon.com" + path)  // only the path is used: it opens inside whichever Luna site is loaded
    }
}
