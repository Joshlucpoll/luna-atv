import Foundation
import TVServices

/// Saves the recently played games that recent-games.js reads off Luna's home page into the App Group,
/// then asks tvOS to reload the Top Shelf.
enum RecentGamesStore {
    /// `body`: [{title, path, image}], most recent first; an empty list clears the Top Shelf (signed out / no games).
    static func update(_ body: Any) {
        guard let list = body as? [[String: Any]] else { return Log.write("recent: ignored malformed message") }
        var seen = Set<String>()
        let games = list.compactMap { d -> RecentGame? in
            // Page data is untrusted: Luna game paths only, art only from Amazon's image CDN over https.
            guard let title = d["title"] as? String, !title.isEmpty, let path = d["path"] as? String,
                  RecentGames.isGamePath(path), seen.insert(path).inserted,  // Top Shelf identifiers must be unique
                  let image = (d["image"] as? String).flatMap(URL.init(string:)), RecentGames.isArtURL(image) else { return nil }
            return RecentGame(title: String(title.prefix(100)), path: path, image: image)
        }.prefix(10)
        guard Array(games) != RecentGames.load() else { return }
        guard RecentGames.save(Array(games)) else { return Log.write("recent: no App Group (entitlement missing?)") }
        TVTopShelfContentProvider.topShelfContentDidChange()
        Log.write("recent: \(games.count) games saved for the Top Shelf")
    }
}

/// Top Shelf picks arrive as lunatv:// URLs, possibly before the web view exists (cold launch).
enum Launch {
    static var pending: URL?
    static var open: ((URL) -> Void)?
    static func handle(_ action: URL) {
        guard let url = RecentGames.lunaURL(fromAction: action) else { return Log.write("open: ignored \(action)") }
        Log.write("open: \(url.path) (\(open == nil ? "on launch" : "now"))")
        if let open { open(url) } else { pending = url }
    }
}
