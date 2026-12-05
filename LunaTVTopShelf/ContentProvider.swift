import TVServices

/// Fills the Top Shelf (shown above the dock when LunaTV is focused) with recently played Luna games.
/// With no saved games it returns nil, and tvOS falls back to the static Top Shelf image.
final class ContentProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent(completionHandler: @escaping (TVTopShelfContent?) -> Void) {
        let items = RecentGames.load().compactMap { game -> TVTopShelfSectionedItem? in
            guard let action = RecentGames.actionURL(game) else { return nil }
            let item = TVTopShelfSectionedItem(identifier: game.path)
            item.title = game.title
            item.imageShape = .poster  // closest shape to Luna's 3:4 box art; tvOS crops the edges slightly
            item.setImageURL(game.image, for: .screenScale1x)
            item.setImageURL(game.image, for: .screenScale2x)
            item.displayAction = TVTopShelfAction(url: action)
            item.playAction = TVTopShelfAction(url: action)
            return item
        }
        guard !items.isEmpty else { return completionHandler(nil) }
        let section = TVTopShelfItemCollection(items: items)
        section.title = "Recently Played"
        completionHandler(TVTopShelfSectionedContent(sections: [section]))
    }
}
