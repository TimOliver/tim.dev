import XCTest
import SwiftSoup
@testable import IgniteStarter

final class ThreadsEmbedTests: XCTestCase {
    private let announcement = "https://www.threads.com/share/GApDQQRs-"
    private let reply = "https://www.threads.com/@camroth/post/DgF_-tip6-l"

    func testSeparateCardsAndLocalMedia() throws {
        let raw = try ArticleMarkdownRenderer(markdown: "\(announcement)\n\nMy commentary.\n\n<\(reply)>", removeTitleFromBody: false).body
        let page = ArticleImages.enhance(ArticleContent.normalizedHTML(raw))
        let document = try SwiftSoup.parseBodyFragment(page)
        XCTAssertEqual(try document.select("blockquote[data-platform=threads]").size(), 2)
        XCTAssertEqual(try document.select("blockquote + p + blockquote .reply-context").text(), "Replying to @chrisclaredesign")
        XCTAssertEqual(try document.select(".text a").text(), "@timoliver")
        XCTAssertEqual(try document.select(".gallery-scroller a[data-lightbox]").size(), 3)
        XCTAssertEqual(try document.select("img").size(), 5)
        for image in try document.select("img").array() {
            XCTAssertTrue(try image.attr("src").hasPrefix("/img/posts/threads/"))
            XCTAssertTrue(try image.attr("srcset").hasPrefix("/img/posts/threads/"))
        }
        let feed = ArticleContent.feedHTML(raw, relativeTo: URL(string: "https://tim.dev/")!)
        XCTAssertTrue(feed.contains("https://tim.dev/img/posts/threads/DgF0sLmCUVc/1.jpg"))
        XCTAssertFalse(feed.contains("srcset") || feed.contains("data-lightbox"))
    }

    func testReplyAloneAndOrdinaryLinks() {
        let card = ArticleContent.normalizedHTML("<p>https://www.threads.com/share/MNfQLL7xP</p>")
        XCTAssertTrue(card.contains("Cameron Roth"))
        XCTAssertFalse(card.contains("gallery-scroller") || card.contains("Christopher Clare"))
        let raw = "<p>See \(reply)</p><pre><p>\(announcement)</p></pre><p>https://www.threads.com/share/unknown</p>"
        XCTAssertEqual(ArticleContent.normalizedHTML(raw), raw)
    }
}
