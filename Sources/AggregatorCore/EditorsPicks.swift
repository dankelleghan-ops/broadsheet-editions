import Foundation

// MARK: - Editors' picks (additive edition field)
//
// Four outlets publish a free top-stories feed: the stories the newsroom itself puts first. An edition article
// that appears in its own outlet's feed is an "editors' pick"; the compiler lists those guids in the edition's
// optional `editorsPickGUIDs` field and the app's editor gives the event a small bonus per outlet (see
// `EditorsPickCache` / `EventImportance`). Only the official RSS feeds are fetched.

enum EditorsPickFeeds {
    /// sourceID -> that outlet's top-stories feed.
    static let feeds: [(sourceID: String, url: URL)] = [
        ("bbc", URL(string: "https://feeds.bbci.co.uk/news/rss.xml")!),
        ("npr", URL(string: "https://feeds.npr.org/1002/rss.xml")!),
        ("abcnews", URL(string: "https://abcnews.go.com/abcnews/topstories")!),
        ("cnbc", URL(string: "https://www.cnbc.com/id/100003114/device/rss/rss.html")!),
    ]

    /// Identity of a story for matching: host without "www." (abcnews.go.com and abcnews.com are one host), path
    /// without a trailing slash, no query, no fragment, lowercased. A string that is not a web address (a bare
    /// guid) is only trimmed and lowercased.
    static func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), var host = components.host?.lowercased(), !host.isEmpty else {
            return trimmed.lowercased()
        }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if host == "abcnews.go.com" { host = "abcnews.com" }
        var path = components.path.lowercased()
        while path.hasSuffix("/") { path.removeLast() }
        return host + path
    }

    private static func endpoint(_ url: URL) -> FeedEndpoint { FeedEndpoint(url: url, defaultCategory: .us) }

    /// The normalized link and guid of every item in one feed. Malformed XML yields none.
    static func keys(xml: Data, feedURL: URL) -> Set<String> {
        guard let items = try? FeedParser().parse(data: xml, endpoint: endpoint(feedURL)) else { return [] }
        var keys = Set<String>()
        for item in items {
            keys.insert(normalize(item.url.absoluteString))
            keys.insert(normalize(item.guid))
        }
        return keys
    }

    /// Fetches the four feeds concurrently. A failing feed is logged and skipped. Result: sourceID -> normalized keys.
    static func fetch(client: AggregatorHTTPClient) async -> [String: Set<String>] {
        let perFeed: [(String, Set<String>)] = await boundedConcurrentMap(feeds, limit: 4) { feed in
            do {
                let response = try await client.get(feed.url, maxBytes: FetchLimits.pageBytes)
                let keys = keys(xml: response.data, feedURL: feed.url)
                if keys.isEmpty {
                    DiagnosticsLog.shared.log(.warn, source: "picks", "no items parsed from \(feed.url.absoluteString)")
                }
                return (feed.sourceID, keys)
            } catch {
                DiagnosticsLog.shared.log(.warn, source: "picks", "feed fetch failed for \(feed.url.absoluteString): \(error)")
                return (feed.sourceID, [])
            }
        }
        return Dictionary(perFeed, uniquingKeysWith: { $0.union($1) })
    }

    /// Guids (in edition order) of the articles whose own outlet lists them: url or guid equals an item's link or guid.
    static func pickGUIDs(articles: [EditionArticle], keysBySource: [String: Set<String>]) -> [String] {
        articles.compactMap { article in
            guard let keys = keysBySource[article.sourceID], !keys.isEmpty else { return nil }
            return keys.contains(normalize(article.url)) || keys.contains(normalize(article.guid)) ? article.guid : nil
        }
    }
}
