import XCTest
@testable import AggregatorCore

/// Editors' picks: the four outlet top-stories feeds saved 2026-12-09 (BroadsheetTests/Fixtures/editors-picks) matched against the
/// live edition's bbc / npr / abcnews / cnbc articles of the same day (guid, url, sourceID, title only).
final class EditorsPicksTests: XCTestCase {
    private var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BroadsheetTests/Fixtures/editors-picks")
    }

    private func data(_ name: String) throws -> Data { try Data(contentsOf: fixturesDir.appendingPathComponent(name)) }

    override func setUp() { DiagnosticsLog.shared.isSilenced = true }
    override func tearDown() { DiagnosticsLog.shared.isSilenced = false }

    private struct Slice: Decodable {
        struct Row: Decodable { let guid: String; let url: String; let sourceID: String; let title: String }
        let articles: [Row]
    }

    private func sliceArticles() throws -> [EditionArticle] {
        try JSONDecoder().decode(Slice.self, from: data("edition-picks-slice.json")).articles.map {
            EditionArticle(guid: $0.guid, url: $0.url, sourceID: $0.sourceID, title: $0.title, author: nil,
                           publishedAt: "2026-12-09T12:00:00Z", bodyBlocksJSON: "[]", topImageURL: nil, attribution: nil)
        }
    }

    private func stubAllFeeds(_ client: FakeHTTPClient) throws {
        let names = ["bbc": "bbc.xml", "npr": "npr.xml", "abcnews": "abcnews.xml", "cnbc": "cnbc.xml"]
        for feed in EditorsPickFeeds.feeds {
            client.stubs[feed.url.absoluteString] = .init(data: try data(names[feed.sourceID]!), etag: nil, lastModified: nil)
        }
    }

    // MARK: Normalizing

    func testNormalizeDropsWWWQueryFragmentSlashAndCase() {
        XCTAssertEqual(EditorsPickFeeds.normalize("https://www.BBC.co.uk/News/articles/ABC123?at_medium=RSS&at_campaign=rss#0"),
                       "bbc.co.uk/news/articles/abc123")
        XCTAssertEqual(EditorsPickFeeds.normalize("https://npr.org/2026/12/09/story/"), "npr.org/2026/12/09/story")
        XCTAssertEqual(EditorsPickFeeds.normalize("  Some-Bare-GUID  "), "some-bare-guid")
    }

    func testABCNewsHostsAreOne() {
        XCTAssertEqual(EditorsPickFeeds.normalize("https://abcnews.go.com/Politics/story-id/123?id=1"),
                       EditorsPickFeeds.normalize("https://abcnews.com/Politics/story-id/123"))
        XCTAssertEqual(EditorsPickFeeds.normalize("https://www.abcnews.com/Politics/story-id/123"),
                       "abcnews.com/politics/story-id/123")
    }

    func testPickMatchesGUIDOrURLAndOnlyOwnOutlet() {
        let keys: [String: Set<String>] = ["bbc": [EditorsPickFeeds.normalize("https://www.bbc.co.uk/news/articles/a1")]]
        func article(_ guid: String, _ url: String, _ source: String) -> EditionArticle {
            EditionArticle(guid: guid, url: url, sourceID: source, title: "t", author: nil, publishedAt: "2026-12-09T12:00:00Z",
                           bodyBlocksJSON: "[]", topImageURL: nil, attribution: nil)
        }
        let articles = [
            article("g-url", "https://www.bbc.co.uk/news/articles/a1?x=1", "bbc"),
            article("https://www.bbc.co.uk/news/articles/a1#0", "https://elsewhere.example/z", "bbc"),
            article("g-other", "https://www.bbc.co.uk/news/articles/a2", "bbc"),
            article("g-npr", "https://www.bbc.co.uk/news/articles/a1", "npr"),     // another outlet's feed does not vouch for it
        ]
        XCTAssertEqual(EditorsPickFeeds.pickGUIDs(articles: articles, keysBySource: keys),
                       ["g-url", "https://www.bbc.co.uk/news/articles/a1#0"])
    }

    // MARK: Real feeds against the real edition

    func testPicksFoundPerOutletInTheRealSnapshot() async throws {
        let client = FakeHTTPClient()
        try stubAllFeeds(client)
        let keys = await EditorsPickFeeds.fetch(client: client)
        XCTAssertEqual(Set(keys.keys), ["bbc", "npr", "abcnews", "cnbc"])
        let articles = try sliceArticles()
        XCTAssertEqual(articles.count, 215)
        let picks = Set(EditorsPickFeeds.pickGUIDs(articles: articles, keysBySource: keys))
        func count(_ source: String) -> Int { articles.filter { $0.sourceID == source && picks.contains($0.guid) }.count }
        // BBC lists 13 stories; the edition holds two of them under two guids each (#0 and #2 / #3), so 15 articles.
        XCTAssertEqual(count("bbc"), 15)
        XCTAssertEqual(count("npr"), 10)
        XCTAssertEqual(count("abcnews"), 7)
        XCTAssertEqual(count("cnbc"), 5)
        XCTAssertEqual(picks.count, 37)
    }

    func testABCNewsLinksOnAbcnewsComMatchGoComArticles() throws {
        // The feed links use abcnews.com while the edition's articles may carry abcnews.go.com: both count.
        let feedKeys = EditorsPickFeeds.keys(xml: try data("abcnews.xml"), feedURL: EditorsPickFeeds.feeds[2].url)
        XCTAssertFalse(feedKeys.isEmpty)
        XCTAssertTrue(feedKeys.allSatisfy { !$0.hasPrefix("www.") && !$0.contains("abcnews.go.com") })
    }

    func testFailedFeedIsSkippedAndTheRestStillCount() async throws {
        let client = FakeHTTPClient()
        try stubAllFeeds(client)
        client.failURLs.insert(EditorsPickFeeds.feeds[0].url.absoluteString)      // bbc down
        client.stubs[EditorsPickFeeds.feeds[3].url.absoluteString] = .init(data: Data("<rss><channel><item><title>oops".utf8),
                                                                           etag: nil, lastModified: nil) // cnbc malformed
        let keys = await EditorsPickFeeds.fetch(client: client)
        XCTAssertTrue((keys["bbc"] ?? []).isEmpty)
        XCTAssertTrue((keys["cnbc"] ?? []).isEmpty)
        let picks = Set(EditorsPickFeeds.pickGUIDs(articles: try sliceArticles(), keysBySource: keys))
        let articles = try sliceArticles()
        XCTAssertEqual(articles.filter { $0.sourceID == "npr" && picks.contains($0.guid) }.count, 10)
        XCTAssertEqual(articles.filter { ($0.sourceID == "bbc" || $0.sourceID == "cnbc") && picks.contains($0.guid) }.count, 0)
    }

    func testAllFeedsDownMeansNoPicks() async throws {
        let keys = await EditorsPickFeeds.fetch(client: FakeHTTPClient())
        XCTAssertTrue(EditorsPickFeeds.pickGUIDs(articles: try sliceArticles(), keysBySource: keys).isEmpty)
    }

    // MARK: Edition contract

    func testFieldOmittedWhenNilWrittenWhenPresentAndSchemaStaysOne() throws {
        var edition = Edition(schemaVersion: 1, generatedAt: "2026-12-09T12:00:00Z", windowHours: 48, articles: [])
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: edition.encodedJSON()) as? [String: Any])
        XCTAssertNil(object["editorsPickGUIDs"])
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "generatedAt", "windowHours", "articles"])
        edition.editorsPickGUIDs = ["a", "b"]
        let data = try edition.encodedJSON()
        object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["editorsPickGUIDs"] as? [String], ["a", "b"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(try JSONDecoder().decode(Edition.self, from: data), edition)
    }

    func testOldBundleWithoutTheKeyDecodes() throws {
        let json = #"{"schemaVersion":1,"generatedAt":"2026-12-09T12:00:00Z","windowHours":48,"articles":[]}"#
        let edition = try JSONDecoder().decode(Edition.self, from: Data(json.utf8))
        XCTAssertNil(edition.editorsPickGUIDs)
    }
}
