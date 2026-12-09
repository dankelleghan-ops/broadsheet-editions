import Foundation

// MARK: - Outside front pages (additive edition field)
//
// The NYT Home Page feed lists stories in homepage order (item 1 = the homepage lead); the six Dow Jones
// (WSJ) feeds are newest-first, so WSJ items carry no rank. The app uses them only as a ranking signal for
// events it already has -- the articles themselves are never shown, linked or downloaded. Only the official
// RSS feed URLs are fetched; nytimes.com / wsj.com pages never are.

struct OutsideFrontPageItem: Codable, Equatable {
    /// "nyt" or "wsj".
    let outlet: String
    /// 1-based homepage position; NYT only.
    let rank: Int?
    let title: String
    let description: String?
    let link: String
}

struct OutsideFrontPages: Codable, Equatable {
    /// ISO8601 UTC time the feeds were fetched.
    let fetchedAt: String
    let items: [OutsideFrontPageItem]
}

enum OutsideFeeds {
    static let nytURL = URL(string: "https://rss.nytimes.com/services/xml/rss/nyt/HomePage.xml")!
    static let wsjURLs: [URL] = [
        "RSSWorldNews", "RSSUSnews", "socialpoliticsfeed", "WSJcomUSBusiness", "RSSMarketsMain", "RSSWSJD"
    ].map { URL(string: "https://feeds.content.dowjones.io/public/rss/\($0)")! }

    private static let endpoint = FeedEndpoint(url: nytURL, defaultCategory: .us)

    /// NYT items in feed order, rank = position (1-based). Malformed XML yields no items.
    static func parse(nytXML: Data) -> [OutsideFrontPageItem] {
        guard let items = try? FeedParser().parse(data: nytXML, endpoint: endpoint) else { return [] }
        var seenLinks = Set<String>()
        var result: [OutsideFrontPageItem] = []
        for item in items {
            let link = item.url.absoluteString
            guard !seenLinks.contains(link), !item.title.isEmpty else { continue }
            seenLinks.insert(link)
            result.append(OutsideFrontPageItem(outlet: "nyt", rank: result.count + 1, title: item.title,
                                               description: clean(item.summary), link: link))
        }
        return result
    }

    /// WSJ items published at or after `windowStart` (items with no date are dropped), no rank. Malformed XML yields none.
    static func parse(wsjXML: Data, windowStart: Date) -> [OutsideFrontPageItem] {
        guard let items = try? FeedParser().parse(data: wsjXML, endpoint: endpoint) else { return [] }
        return items.compactMap { item in
            guard let published = item.publishedAt, published >= windowStart, !item.title.isEmpty else { return nil }
            return OutsideFrontPageItem(outlet: "wsj", rank: nil, title: item.title,
                                        description: clean(item.summary), link: item.url.absoluteString)
        }
    }

    /// Fetches the seven feeds concurrently. A failing feed is logged and skipped; nil when nothing came back.
    static func fetch(client: AggregatorHTTPClient, now: Date, windowSeconds: TimeInterval) async -> OutsideFrontPages? {
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let urls = [nytURL] + wsjURLs
        let perFeed: [[OutsideFrontPageItem]] = await boundedConcurrentMap(urls, limit: 7) { url in
            do {
                let response = try await client.get(url, maxBytes: FetchLimits.pageBytes)
                let items = url == nytURL ? parse(nytXML: response.data)
                                          : parse(wsjXML: response.data, windowStart: windowStart)
                if items.isEmpty {
                    DiagnosticsLog.shared.log(.warn, source: "outside", "no items parsed from \(url.absoluteString)")
                }
                return items
            } catch {
                DiagnosticsLog.shared.log(.warn, source: "outside", "feed fetch failed for \(url.absoluteString): \(error)")
                return []
            }
        }
        var seenWSJ = Set<String>()
        var items: [OutsideFrontPageItem] = []
        for feedItems in perFeed {
            for item in feedItems {
                if item.outlet == "wsj" {
                    // The same story appears in several WSJ feeds; the link minus its tracking query is the identity.
                    guard seenWSJ.insert(stableKey(item.link)).inserted else { continue }
                }
                items.append(item)
            }
        }
        guard !items.isEmpty else { return nil }
        return OutsideFrontPages(fetchedAt: EditionDates.string(from: now), items: items)
    }

    private static func stableKey(_ link: String) -> String {
        link.split(separator: "?", maxSplits: 1).first.map(String.init) ?? link
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
