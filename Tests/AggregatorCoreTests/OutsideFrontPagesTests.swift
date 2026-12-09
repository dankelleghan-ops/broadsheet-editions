import XCTest
@testable import AggregatorCore

/// Outside front pages: NYT homepage order and WSJ coverage, parsed from the real feeds saved 2026-12-09 00:06Z
/// (BroadsheetTests/Fixtures/outside-front-pages).
final class OutsideFrontPagesTests: XCTestCase {
    private var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BroadsheetTests/Fixtures/outside-front-pages")
    }

    private func data(_ name: String) throws -> Data { try Data(contentsOf: fixturesDir.appendingPathComponent(name)) }

    /// 2026-12-09T00:06:00Z
    private let now = Date(timeIntervalSince1970: 1_796_774_760)
    private let wsjTitle = "U.S. Accuses Chinese Executive"

    override func setUp() { DiagnosticsLog.shared.isSilenced = true }
    override func tearDown() { DiagnosticsLog.shared.isSilenced = false }

    func testNYTRanksFollowFeedOrder() throws {
        let items = OutsideFeeds.parse(nytXML: try data("nyt-homepage.xml"))
        XCTAssertEqual(items.count, 18)
        XCTAssertEqual(items[0].title, "Megaspeed, an Nvidia Customer, Had Multiple Contacts With China’s Spy Agency")
        XCTAssertEqual(items.map(\.rank), Array(1...18).map { Optional($0) })
        XCTAssertTrue(items.allSatisfy { $0.outlet == "nyt" })
        XCTAssertEqual(items[2].title, "How AOC Decided to Run for Senate Instead of for President")
        XCTAssertEqual(items[3].title, "AOC Made Her High-Stakes Senate Decision After Sharing Her Musings on Social Media")
    }

    func testWSJDedupesAcrossFeeds() async throws {
        let client = FakeHTTPClient()
        for (index, url) in OutsideFeeds.wsjURLs.enumerated() {
            let name = ["wsj-RSSWorldNews", "wsj-RSSUSnews", "wsj-socialpoliticsfeed", "wsj-WSJcomUSBusiness",
                        "wsj-RSSMarketsMain", "wsj-RSSWSJD"][index]
            client.stubs[url.absoluteString] = .init(data: try data("\(name).xml"), etag: nil, lastModified: nil)
        }
        client.stubs[OutsideFeeds.nytURL.absoluteString] = .init(data: try data("nyt-homepage.xml"), etag: nil, lastModified: nil)
        let fetched = await OutsideFeeds.fetch(client: client, now: now, windowSeconds: 48 * 3600)
        let pages = try XCTUnwrap(fetched)
        let wsj = pages.items.filter { $0.outlet == "wsj" }
        XCTAssertEqual(wsj.filter { $0.title.hasPrefix(wsjTitle) }.count, 1, "same story in four feeds must appear once")
        XCTAssertEqual(Set(wsj.map(\.link)).count, wsj.count)
        XCTAssertTrue(wsj.allSatisfy { $0.rank == nil })
        XCTAssertEqual(pages.items.filter { $0.outlet == "nyt" }.count, 18)
        XCTAssertEqual(pages.fetchedAt, "2026-12-09T00:06:00Z")
    }

    func testWSJDropsItemsOutsideWindow() throws {
        let xml = try data("wsj-RSSUSnews.xml")
        let all = OutsideFeeds.parse(wsjXML: xml, windowStart: .distantPast)
        XCTAssertGreaterThan(all.count, 5)
        // Newest item in this feed is 2026-12-08 23:36Z: a window starting after it keeps nothing.
        XCTAssertTrue(OutsideFeeds.parse(wsjXML: xml, windowStart: now).isEmpty)
        // A window starting at 20:00Z on the 8th keeps some but not all.
        let cutoff = Date(timeIntervalSince1970: 1_796_774_760 - 4 * 3600 - 6 * 60)
        let recent = OutsideFeeds.parse(wsjXML: xml, windowStart: cutoff)
        XCTAssertGreaterThan(recent.count, 0)
        XCTAssertLessThan(recent.count, all.count)
        XCTAssertTrue(recent.contains { $0.title == "What We Know About the Fatal New York Subway Attack" })
    }

    func testMalformedNYTYieldsNoNYTItems() async throws {
        XCTAssertTrue(OutsideFeeds.parse(nytXML: Data("<rss><channel><item><title>oops".utf8)).isEmpty)
        XCTAssertTrue(OutsideFeeds.parse(nytXML: Data()).isEmpty)
        // A compile-time fetch with a broken NYT feed still yields the WSJ items.
        let client = FakeHTTPClient()
        client.stubs[OutsideFeeds.nytURL.absoluteString] = .init(data: Data("<rss><channel><item><title>oops".utf8), etag: nil, lastModified: nil)
        client.stubs[OutsideFeeds.wsjURLs[1].absoluteString] = .init(data: try data("wsj-RSSUSnews.xml"), etag: nil, lastModified: nil)
        let fetched = await OutsideFeeds.fetch(client: client, now: now, windowSeconds: 48 * 3600)
        let pages = try XCTUnwrap(fetched)
        XCTAssertTrue(pages.items.allSatisfy { $0.outlet == "wsj" })
        XCTAssertFalse(pages.items.isEmpty)
    }

    func testAllFeedsFailingYieldsNil() async {
        let client = FakeHTTPClient()
        let pages = await OutsideFeeds.fetch(client: client, now: now, windowSeconds: 48 * 3600)
        XCTAssertNil(pages)
    }
}
