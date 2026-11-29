// The minifier step and the site checker, on small stand-in builds.

import Foundation
@testable import SiteTools
import XCTest

final class AssetMinifierTests: XCTestCase {
    static let css = """
        /* A comment the browser doesn't need. */
        .card {
            color: var(--text);   /* trailing comment */
            content: "/* not a comment */";
            width: calc(100% - 2 * var(--pad));
        }

        """
    static let js = """
        // A comment the browser doesn't need.
        (function () {
            var url = 'https://tim.dev/'; // the // inside the string must survive
            var re = /^(auto|light|dark)$/;
            return url + re.source;
        })();

        """
    var build: URL!
    let files = ["css/site.css": css, "css/site.1a2b3c4d.css": css, "js/site.js": js, "js/site.5e6f7a8b.js": js,
                 "css/lightbox3.css": css, "js/lightbox3.umd.js": js, "js/embla-carousel.umd.js": js, "js/lite-yt-embed.js": js]

    override func setUpWithError() throws {
        build = try Fixture.temporaryDirectory(self).appendingPathComponent("Build")
        for (path, text) in files { try Data(text.utf8).write(to: build.appendingPathComponent(path), creatingDirectories: true) }
    }

    func read(_ path: String) throws -> String { try String(contentsOf: build.appendingPathComponent(path), encoding: .utf8) }
    func minify(_ folder: URL? = nil) throws -> Int32 {
        var status: Int32 = 0
        _ = try capture { status = try AssetMinifier.run(build: folder ?? build) }
        return status
    }

    func testMinifiesOwnFilesAndTheirHashedCopies() throws {
        XCTAssertEqual(try minify(), 0)
        for path in ["css/site.css", "css/site.1a2b3c4d.css"] {
            let css = try read(path)
            XCTAssertFalse(css.contains("A comment"))
            XCTAssertFalse(css.contains("trailing comment"))
            XCTAssertTrue(css.contains("\"/* not a comment */\""))
            XCTAssertTrue(css.contains("calc(100% - 2 * var(--pad))"))
            XCTAssertLessThan(css.count, Self.css.count)
        }
        for path in ["js/site.js", "js/site.5e6f7a8b.js"] {
            let js = try read(path)
            XCTAssertFalse(js.contains("A comment"))
            XCTAssertTrue(js.contains("'https://tim.dev/'"))
            XCTAssertTrue(js.contains("/^(auto|light|dark)$/"))
            XCTAssertLessThan(js.count, Self.js.count)
        }
    }

    func testLeavesVendoredFilesUntouched() throws {
        _ = try minify()
        for path in ["css/lightbox3.css", "js/lightbox3.umd.js", "js/embla-carousel.umd.js", "js/lite-yt-embed.js"] {
            XCTAssertEqual(try read(path), files[path], path)
        }
    }

    func testIsIdempotent() throws {
        _ = try minify()
        let once = [try read("css/site.css"), try read("js/site.js")]
        _ = try minify()
        XCTAssertEqual([try read("css/site.css"), try read("js/site.js")], once)
    }

    func testFailsOnAnEmptyBuild() throws {
        let empty = build.deletingLastPathComponent().appendingPathComponent("Empty")
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("css"), withIntermediateDirectories: true)
        XCTAssertEqual(try minify(empty), 1)
    }
}

final class SiteCheckTests: XCTestCase {
    static let postURL = "https://tim.dev/2024/01/01/example/"
    var root: URL!

    override func setUpWithError() throws {
        root = try Fixture.temporaryDirectory(self)
        for (relative, canonical) in [("index.html", "https://tim.dev/"), ("2024/01/01/example/index.html", Self.postURL)] {
            try write(relative, """
                <html lang="en"><head><title>Example</title><meta name="description" content="Example">\
                <link rel="canonical" href="\(canonical)"><meta property="og:url" content="\(canonical)">\
                <link rel="stylesheet" href="/css/site.css"></head><body>Example</body></html>
                """)
        }
        try write("css/site.css", #"body { background-image: url("../img/background.svg"); }"#)
        try write("img/background.svg", #"<svg xmlns="http://www.w3.org/2000/svg"/>"#)
        try write("sitemap.xml", "<urlset><url><loc>https://tim.dev/</loc></url><url><loc>\(Self.postURL)</loc></url></urlset>")
        for name in ["feed", "feed-dev", "feed-icomics", "feed-oss", "feed-personal"] {
            try write("\(name).xml", "<rss><channel><item><link>\(Self.postURL)</link><guid>\(Self.postURL)</guid>"
                      + "<description>Example</description></item></channel></rss>")
        }
    }

    func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path), creatingDirectories: true)
    }

    func read(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

    func validate() throws -> [String] {
        var checker = SiteChecker(root: root)
        _ = try checker.check()
        return checker.errors.sorted()
    }

    func testValidFixtureSucceeds() throws {
        XCTAssertEqual(try validate(), [])
    }

    func testMissingFeedItemDestinationFails() throws {
        let missing = "https://tim.dev/2024/01/01/missing/"
        try write("feed.xml", try read("feed.xml").replacingOccurrences(of: Self.postURL, with: missing))
        XCTAssertEqual(try validate(), ["feed.xml: missing feed item destination: \(missing)"])
    }

    func testMissingRelativeCSSAssetFails() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("img/background.svg"))
        XCTAssertEqual(try validate(), ["css/site.css: missing CSS asset: ../img/background.svg"])
    }

    func testSitemapURLWithoutTrailingSlashFails() throws {
        let bare = String(Self.postURL.dropLast())
        try write("sitemap.xml", try read("sitemap.xml").replacingOccurrences(of: Self.postURL, with: bare))
        XCTAssertEqual(try validate(), ["sitemap.xml: sitemap URL lacks the canonical trailing slash: \(bare)"])
    }

    func testLightboxTriggerWithoutScriptFails() throws {
        let page = "2024/01/01/example/index.html"
        try write(page, try read(page).replacingOccurrences(of: "<body>Example", with: #"<body><a href="/css/site.css" data-lightbox>Example</a>"#))
        XCTAssertEqual(try validate(), ["\(page): uses data-lightbox but does not load /js/lightbox3.umd.js"])
    }

    func testPageWithoutTitleLangOrDescriptionFails() throws {
        let page = "2024/01/01/example/index.html"
        try write(page, try read(page)
            .replacingOccurrences(of: #"<html lang="en">"#, with: "<html>")
            .replacingOccurrences(of: "<title>Example</title>", with: "")
            .replacingOccurrences(of: #"<meta name="description" content="Example">"#, with: ""))
        XCTAssertEqual(try validate(), [
            "\(page): missing <html lang>",
            "\(page): needs exactly one non-empty <title>",
            "\(page): needs exactly one non-empty meta description",
        ])
    }

    func testDotfileInBuildFails() throws {
        try Data([0]).write(to: root.appendingPathComponent("img/.DS_Store"))
        XCTAssertEqual(try validate(), ["img/.DS_Store: dotfile in the build output"])
    }

    func testNestedAnchorsDuplicateIDsFragmentsAndMarkdownFail() throws {
        let page = "2024/01/01/example/index.html"
        try write(page, try read(page).replacingOccurrences(of: "<body>Example", with: """
            <body><a href="/"><a href="#gone">x</a></a><p id="a"></p><p id="a"></p><p>[link](/foo)</p>\
            <pre>[code](/fine)</pre><script>if (a<b) { "<a href='/missing'>" }</script>
            """))
        XCTAssertEqual(try validate(), [
            "\(page): duplicate IDs: ['a']",
            "\(page): missing fragment: #gone",
            "\(page): nested anchors",
            "\(page): unrendered Markdown link/image outside code",
        ])
    }

    func testTokenizerDecodesEntitiesAndSkipsComments() {
        let page = Page(#"<!-- <a href="/hidden"> --><A HREF="/a?x=1&amp;y=2" ID=top>T&eacute;</A><img srcset="/1.jpg 1x, /2.jpg 2x">"#)
        XCTAssertEqual(page.references.map(\.url), ["/a?x=1&y=2", "/1.jpg", "/2.jpg"])
        XCTAssertEqual(page.ids, ["top"])
        XCTAssertEqual(page.text, "Té")
    }
}
