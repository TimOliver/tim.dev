// The deploy against a local stand-in storage zone.

import Foundation
@testable import SiteTools
import XCTest

final class DeployTests: XCTestCase {
    var build: URL!
    var zoneRoot: URL!
    var zone: LocalZone!

    override func setUpWithError() throws {
        let root = try Fixture.temporaryDirectory(self)
        build = root.appendingPathComponent("Build")
        zoneRoot = root.appendingPathComponent("zone")
        zone = LocalZone(root: zoneRoot)
        for (path, text) in ["index.html": "home", "404.html": "missing", "2026/11/18/post/index.html": "post",
                             "css/site.abc.css": "css", "img/a.jpg": "a", "feed.xml": "feed"] {
            try write(path, text)
        }
    }

    func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: build.appendingPathComponent(path), creatingDirectories: true)
    }

    func remove(_ path: String) throws { try FileManager.default.removeItem(at: build.appendingPathComponent(path)) }

    /// Runs a deploy, capturing what it printed.
    func deploy(_ deployer: Deployer? = nil, dryRun: Bool = false, force: Bool = false) throws -> (changed: [String], removed: [String], log: [String]) {
        var result: (changed: [String], removed: [String]) = ([], [])
        let log = try capture { result = try (deployer ?? Deployer(zone: zone, site: "https://tim.dev")).deploy(build: build, dryRun: dryRun, force: force) }
        return (result.changed, result.removed, log)
    }

    func purged(_ log: [String]) -> [String] { log.filter { $0.hasPrefix("purge: ") }.map { String($0.dropFirst(7)) }.sorted() }

    func testFirstDeployUploadsEverythingAndPurgesNothing() throws {
        let (changed, removed, log) = try deploy()
        XCTAssertEqual(changed.count, 6)
        XCTAssertEqual(removed, [])
        XCTAssertEqual(purged(log), [])
        XCTAssertEqual(try String(contentsOf: zoneRoot.appendingPathComponent("2026/11/18/post/index.html"), encoding: .utf8), "post")
    }

    func testRedeployOfSameBuildDoesNothing() throws {
        _ = try deploy()
        let (changed, removed, log) = try deploy()
        XCTAssertEqual(changed, [])
        XCTAssertEqual(removed, [])
        XCTAssertEqual(purged(log), [])
    }

    func testOnlyChangesUploadPagesLastAndExactURLsPurge() throws {
        _ = try deploy()
        try write("index.html", "home v2")
        try write("css/site.def.css", "css v2")
        try remove("css/site.abc.css")
        try write("img/a.jpg", "a v2")
        let (changed, removed, log) = try deploy()
        XCTAssertEqual(changed, ["css/site.def.css", "img/a.jpg", "index.html"])
        XCTAssertEqual(removed, ["css/site.abc.css"])
        XCTAssertEqual(purged(log), ["https://tim.dev/", "https://tim.dev/css/site.abc.css",
                                     "https://tim.dev/img/a.jpg", "https://tim.dev/index.html"])
        XCTAssertFalse(zoneRoot.appendingPathComponent("css/site.abc.css").isFile)
        XCTAssertEqual(try String(contentsOf: zoneRoot.appendingPathComponent("index.html"), encoding: .utf8), "home v2")
    }

    func testRemovedFilesAreDeletedBeforeThePurge() throws {
        _ = try deploy()
        try remove("img/a.jpg")
        var deployer = Deployer(zone: zone, site: "https://tim.dev")
        deployer.willPurge = { XCTAssertFalse(self.zoneRoot.appendingPathComponent("img/a.jpg").isFile, "deleted first") }
        let (_, removed, log) = try deploy(deployer)
        XCTAssertEqual(removed, ["img/a.jpg"])
        XCTAssertEqual(purged(log), ["https://tim.dev/img/a.jpg"])
    }

    func testDryRunChangesNothing() throws {
        let (changed, _, _) = try deploy(dryRun: true)
        XCTAssertEqual(changed.count, 6)
        XCTAssertFalse(zoneRoot.isDirectory)
    }

    func testRefusesAnUnfinishedBuild() throws {
        try remove("404.html")
        XCTAssertThrowsError(try deploy())
    }

    func testRefusesToDeleteMostOfTheSiteWithoutForce() throws {
        for n in 0..<60 { try write("img/extra\(n).jpg", String(n)) }
        _ = try deploy()
        for n in 0..<60 { try remove("img/extra\(n).jpg") }
        XCTAssertThrowsError(try deploy())
        XCTAssertTrue(zoneRoot.appendingPathComponent("img/extra0.jpg").isFile)
        _ = try deploy(force: true)
        XCTAssertFalse(zoneRoot.appendingPathComponent("img/extra0.jpg").isFile)
    }

    func testDirectoryPagesPurgeTheirCleanURL() {
        XCTAssertEqual(Deployer.urls(for: "2026/11/18/post/index.html", site: "https://tim.dev"),
                       ["https://tim.dev/2026/11/18/post/", "https://tim.dev/2026/11/18/post/index.html"])
        XCTAssertEqual(Deployer.urls(for: "2011/11/20/誕生日/index.html", site: "https://tim.dev")[0],
                       "https://tim.dev/2011/11/20/%E8%AA%95%E7%94%9F%E6%97%A5/")
        // No wildcards anywhere: Bunny would treat them as rate-limited prefix purges.
        for path in ["index.html", "img/a.jpg", "feed.xml"] {
            XCTAssertFalse(Deployer.urls(for: path, site: "https://tim.dev").contains { $0.contains("*") })
        }
    }

    func testPurgesAreExactEvenForFolderURLs() throws {
        var calls: [String] = []
        let lock = NSLock()
        var deployer = Deployer(zone: zone, site: "https://tim.dev")
        deployer.purgeRequest = { url in lock.lock(); calls.append(url); lock.unlock() }
        _ = try capture { try deployer.purge(["https://tim.dev/", "https://tim.dev/img/a.jpg"], dryRun: false) }
        XCTAssertEqual(calls.sorted(), [
            "https://api.bunny.net/purge?url=https%3A%2F%2Ftim.dev%2F&exactPath=true",
            "https://api.bunny.net/purge?url=https%3A%2F%2Ftim.dev%2Fimg%2Fa.jpg&exactPath=true",
        ])
    }

    func testListingWithoutChecksumsFallsBackToTheManifest() throws {
        _ = try deploy()
        XCTAssertTrue(zoneRoot.appendingPathComponent(Deployer.manifest).isFile)
        // A listing that reports files but no hashes (Bunny's docs don't promise them).
        let blind = Deployer(zone: UnhashedZone(inner: zone), site: "https://tim.dev")
        var (changed, removed, _) = try deploy(blind)
        XCTAssertEqual(changed, [])
        XCTAssertEqual(removed, [])
        try write("img/a.jpg", "a v2")
        (changed, _, _) = try deploy(blind)
        XCTAssertEqual(changed, ["img/a.jpg"])
    }

    func testRateLimitedCallsAreRetried() throws {
        var attempts = 0
        let transport = BunnyHTTP.transport, sleep = BunnyHTTP.sleep
        defer { BunnyHTTP.transport = transport; BunnyHTTP.sleep = sleep }
        BunnyHTTP.sleep = { _ in }
        BunnyHTTP.transport = { request in
            attempts += 1
            let status = attempts < 3 ? 429 : 200
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "1"])!
            return .success((Data("ok".utf8), response))
        }
        XCTAssertEqual(try BunnyHTTP.send("POST", "https://api.bunny.net/purge?url=x", key: "k", body: Data()), Data("ok".utf8))
        XCTAssertEqual(attempts, 3)
    }
}

/// A zone whose listing has every file but no checksums.
struct UnhashedZone: Zone {
    let inner: LocalZone
    var isLocal: Bool { true }
    func checksums() throws -> [String: String] { try inner.checksums().mapValues { _ in "" } }
    func put(_ path: String, _ data: Data, checksum: String) throws { try inner.put(path, data, checksum: checksum) }
    func delete(_ path: String) throws { try inner.delete(path) }
    func read(_ path: String) throws -> Data? { try inner.read(path) }
}

/// Runs `body`, returning the lines it printed to stdout.
func capture(_ body: () throws -> Void) throws -> [String] {
    let pipe = Pipe()
    let saved = dup(STDOUT_FILENO)
    fflush(stdout)
    dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
    var output = Data()
    let reader = Thread {
        output = pipe.fileHandleForReading.readDataToEndOfFile()
    }
    reader.start()
    defer {}
    var thrown: Error?
    do { try body() } catch { thrown = error }
    fflush(stdout)
    dup2(saved, STDOUT_FILENO)
    close(saved)
    try pipe.fileHandleForWriting.close()
    while !reader.isFinished { usleep(1000) }
    if let thrown { throw thrown }
    return String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
}
