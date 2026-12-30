// iComics posts as in-app notices: which posts qualify, and what is sent to a
// stand-in for CloudKit.

import CryptoKit
import Foundation
@testable import SiteTools
import XCTest

final class AppNoticesTests: XCTestCase {
    var content: URL!
    var assets: URL!
    let now = AppNotice.date("2027-01-10 12:00:00")!

    override func setUpWithError() throws {
        let root = try Fixture.temporaryDirectory(self)
        content = root.appendingPathComponent("posts")
        assets = root.appendingPathComponent("Assets")
        try post("new", date: "2027-01-08 09:00:00", tags: "development, iComics", extra: "subtitle: Now with: colons\nimage: /img/a.jpg")
        try Fixture.jpeg(Fixture.noise(600, 400)).write(to: assets.appendingPathComponent("img/a.jpg"))
    }

    func post(_ slug: String, date: String, tags: String, extra: String = "published: true") throws {
        let text = "---\ntitle: The \(slug) post\ndate: \(date)\ntags: \(tags)\npath: /2027/01/08/\(slug)/\n\(extra)\n---\nBody\n"
        try Data(text.utf8).write(to: content.appendingPathComponent("\(slug).md"), creatingDirectories: true)
    }

    func current() throws -> [AppNotice] {
        try AppNotice.current(content: content, assets: assets, site: "https://tim.dev/", now: now)
    }

    func testOnlyRecentPublishedTaggedPostsQualify() throws {
        try post("old", date: "2027-01-03 11:59:59", tags: "icomics")
        try post("last-day", date: "2027-01-03 12:00:01", tags: "icomics")
        try post("draft", date: "2027-01-09 09:00:00", tags: "icomics", extra: "published: false")
        try post("other", date: "2027-01-09 09:00:00", tags: "icomics-fans, tech")
        XCTAssertEqual(try current().map(\.recordName), ["blog-2027-01-08-last-day", "blog-2027-01-08-new"])
    }

    func testNoticeFields() throws {
        let notice = try XCTUnwrap(current().first)
        let values = notice.fields.mapValues { ($0 as! [String: Any])["value"]! }
        XCTAssertEqual(values["type"] as? String, "announcement")
        XCTAssertEqual(values["title"] as? String, "The new post")
        XCTAssertEqual(values["subtitle"] as? String, "Now with: colons")
        XCTAssertEqual(values["url"] as? String, "https://tim.dev/2027/01/08/new/")
        XCTAssertEqual(values["minVersion"] as? String, "1.9.0")
        XCTAssertEqual(values["localDurationHours"] as? Int, 3)
        // 15 January, 09:00 in Tokyo, in milliseconds.
        XCTAssertEqual(values["expirationDate"] as? Int64, 1_799_971_200_000)
    }

    func testMissingImageStopsTheRun() throws {
        try post("broken", date: "2027-01-09 09:00:00", tags: "icomics", extra: "image: /img/missing.jpg")
        XCTAssertThrowsError(try current())
    }

    func testThumbnailIsASmallSquare() throws {
        let info = try ImageDecoding.info(try AppNotice.thumbnail(assets.appendingPathComponent("img/a.jpg")))
        XCTAssertEqual([info.width, info.height], [225, 225])
    }

    // MARK: CloudKit

    /// Answers like CloudKit, recording every request.
    final class Server {
        var records: [String] = []
        var refuse = false
        var failures = 0
        var requests: [(path: String, body: Data, request: URLRequest)] = []

        func answer(_ request: URLRequest) -> Result<(Data, HTTPURLResponse), Error> {
            let path = request.url!.path
            requests.append((path, request.httpBody!, request))
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody!)) as? [String: Any] ?? [:]
            var reply: [String: Any] = [:]
            var status = 200
            if failures > 0 {
                failures -= 1
                status = 503
            } else if path.hasSuffix("records/query") {
                // One record a page, to exercise the continuation marker.
                let page = Int(body["continuationMarker"] as? String ?? "0")!
                reply["records"] = records.dropFirst(page).prefix(1).map { ["recordName": $0] }
                if page + 1 < records.count { reply["continuationMarker"] = String(page + 1) }
            } else if path.hasSuffix("assets/upload") {
                reply["tokens"] = [["url": "https://upload.example/file"]]
            } else if path == "/file" {
                reply["singleFile"] = ["receipt": "r", "size": request.httpBody!.count]
            } else {
                reply["records"] = (body["operations"] as! [[String: Any]]).map { operation -> [String: Any] in
                    let name = (operation["record"] as! [String: Any])["recordName"]!
                    return refuse ? ["recordName": name, "serverErrorCode": "ACCESS_DENIED", "reason": "WRITE operation not permitted"]
                        : ["recordName": name]
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return .success((try! JSONSerialization.data(withJSONObject: reply), response))
        }

        var operations: [[String: Any]] {
            requests.filter { $0.path.hasSuffix("records/modify") }.flatMap {
                (try! JSONSerialization.jsonObject(with: $0.body) as! [String: Any])["operations"] as! [[String: Any]]
            }
        }
    }

    let key = P256.Signing.PrivateKey()

    func database(_ server: Server) throws -> CloudKitDatabase {
        var database = try CloudKitDatabase(container: "iCloud.test", environment: "development", keyID: "KEY", privateKey: key.pemRepresentation)
        database.transport = server.answer
        database.sleep = { _ in }
        return database
    }

    func testSyncWritesCurrentPostsAndWithdrawsOnlyItsOwnOldOnes() throws {
        let server = Server()
        server.records = ["made-by-hand", "blog-2026-old", "blog-2027-01-08-new"]
        let log = try capture { try AppNotice.sync(try current(), to: try database(server), dryRun: false) }
        XCTAssertEqual(log, ["update: blog-2027-01-08-new \"The new post\"", "withdraw: blog-2026-old"])
        XCTAssertEqual(server.operations.map { $0["operationType"] as! String }, ["forceReplace", "forceDelete"])
        XCTAssertEqual(server.operations.map { ($0["record"] as! [String: Any])["recordName"] as! String }, ["blog-2027-01-08-new", "blog-2026-old"])
        let fields = (server.operations[0]["record"] as! [String: Any])["fields"] as! [String: [String: Any]]
        XCTAssertEqual((fields["thumbnail"]?["value"] as? [String: Any])?["receipt"] as? String, "r")
    }

    func testDryRunOnlyReads() throws {
        let server = Server()
        server.records = ["blog-2026-old"]
        let log = try capture { try AppNotice.sync(try current(), to: try database(server), dryRun: true) }
        XCTAssertEqual(log, ["announce: blog-2027-01-08-new \"The new post\"", "withdraw: blog-2026-old"])
        XCTAssertEqual(server.requests.map(\.path), ["/database/1/iCloud.test/development/public/records/query"])
    }

    func testARefusedRecordFailsTheRun() throws {
        let server = Server()
        server.refuse = true
        _ = try capture {
            XCTAssertThrowsError(try AppNotice.sync(try current(), to: try database(server), dryRun: false)) {
                XCTAssertTrue("\($0)".contains("ACCESS_DENIED"), "\($0)")
            }
        }
    }

    func testRequestsAreSignedAndServerErrorsRetried() throws {
        let server = Server()
        server.failures = 2
        XCTAssertEqual(try database(server).recordNames(ofType: "PromoEvent"), [])
        XCTAssertEqual(server.requests.count, 3)
        let (path, body, request) = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Apple-CloudKit-Request-KeyID"), "KEY")
        let date = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Apple-CloudKit-Request-ISO8601Date"))
        XCTAssertNotNil(date.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$"#, options: .regularExpression), date)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded:
            XCTUnwrap(request.value(forHTTPHeaderField: "X-Apple-CloudKit-Request-SignatureV1")))))
        let hash = Data(SHA256.hash(data: body)).base64EncodedString()
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data("\(date):\(hash):\(path)".utf8)))
    }

    func testKeyMayFollowAnOpenSSLParametersBlock() throws {
        let pem = "-----BEGIN EC PARAMETERS-----\nBggqhkjOPQMBBw==\n-----END EC PARAMETERS-----\n" + key.pemRepresentation
        let database = try CloudKitDatabase(container: "c", environment: "production", keyID: "k", privateKey: pem)
        XCTAssertEqual(database.key.rawRepresentation, key.rawRepresentation)
        XCTAssertThrowsError(try CloudKitDatabase(container: "c", environment: "production", keyID: "k", privateKey: "nope"))
        XCTAssertThrowsError(try CloudKitDatabase(container: "c", environment: "live", keyID: "k", privateKey: pem))
    }
}
