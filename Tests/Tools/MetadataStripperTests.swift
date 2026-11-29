// The metadata stripper and the pre-commit hook that runs it.

import Foundation
@testable import SiteTools
import XCTest

final class MetadataStripperTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws { root = try Fixture.temporaryDirectory(self) }

    func testJPEGIsStrippedLosslessly() throws {
        let source = root.appendingPathComponent("photo.jpg")
        var image = try Fixture.jpeg(Fixture.noise(80, 40), quality: 91, full: true, icc: Fixture.icc, progressive: true)
        image = Fixture.withEXIF(image, orientation: 1, description: "private metadata")
        image = Fixture.segment(image, marker: 0xFE, payload: Array("a comment".utf8))
        try image.write(to: source)
        let before = try JPEGFile([UInt8](Data(contentsOf: source)))
        XCTAssertTrue(try MetadataStripper.strip(source))
        let bytes = [UInt8](try Data(contentsOf: source))
        let after = try JPEGFile(bytes)
        XCTAssertFalse(after.segments.contains { [0xE1, 0xFE].contains($0.marker) })
        XCTAssertNil(bytes.firstRange(of: Array("private".utf8)))
        XCTAssertEqual(after.iccProfile, Fixture.icc)
        XCTAssertTrue(after.isProgressive)
        XCTAssertEqual(after.quantizationTables, before.quantizationTables)
        // Not one scan byte changed.
        func scans(_ f: JPEGFile) -> [UInt8] {
            f.pieces.flatMap { if case .scanData(let d) = $0 { return Array(d) } else { return [] } }
        }
        XCTAssertEqual(scans(after), scans(before))
        let digest = try Fixture.digest(source)
        XCTAssertFalse(try MetadataStripper.strip(source))
        XCTAssertEqual(try Fixture.digest(source), digest)
    }

    func testJPEGRotationPreservesColourAndEncoderSettings() throws {
        let source = root.appendingPathComponent("portrait.jpg")
        var image = Fixture.solid(80, 40, (255, 0, 0))
        for y in 20..<40 { for x in 0..<80 { Fixture.setPixel(&image, x, y, (0, 0, 255, 255)) } }
        try Fixture.withEXIF(Fixture.jpeg(image, quality: 91, full: true, icc: Fixture.icc, progressive: true),
                             orientation: 6, description: "private metadata").write(to: source)
        // Each component's table (the table ids themselves may be renumbered).
        func componentTables(_ file: JPEGFile) -> [[UInt16]?] { file.components.map { file.quantizationTables[$0.table] } }
        let tables = componentTables(try JPEGFile([UInt8](Data(contentsOf: source))))
        XCTAssertTrue(try MetadataStripper.strip(source))
        let bytes = [UInt8](try Data(contentsOf: source))
        let after = try JPEGFile(bytes)
        let info = try ImageDecoding.info(Data(bytes))
        XCTAssertEqual([info.width, info.height, info.orientation], [40, 80, 1])
        XCTAssertFalse(after.segments.contains { $0.marker == 0xE1 })
        XCTAssertEqual(after.iccProfile, Fixture.icc)
        XCTAssertTrue(after.isProgressive)
        XCTAssertTrue(after.isFullChroma)
        XCTAssertEqual(componentTables(after), tables)
        let pixels = try ImageDecoding.decode(Data(bytes))
        XCTAssertGreaterThan(Fixture.pixel(pixels, 5, 5).b, 200)
        XCTAssertGreaterThan(Fixture.pixel(pixels, 35, 5).r, 200)
        let digest = try Fixture.digest(source)
        XCTAssertFalse(try MetadataStripper.strip(source))
        XCTAssertEqual(try Fixture.digest(source), digest)
    }

    func testPNGStripsTextEXIFAndKeepsPaletteTransparency() throws {
        let source = root.appendingPathComponent("transparent.png")
        let png = Fixture.palettePNG(width: 80, height: 40, palette: [(0, 0, 0), (255, 0, 0)], alphas: [0], icc: Fixture.icc) { x, _ in
            x < 40 ? 0 : 1
        }
        try Fixture.withChunks(png, [
            ("eXIf", Fixture.tiff(orientation: 6)),
            ("iTXt", Array("XML:com.adobe.xmp".utf8) + [0, 0, 0, 0, 0] + Array("private metadata".utf8)),
        ]).write(to: source)
        XCTAssertTrue(try MetadataStripper.strip(source))
        let bytes = [UInt8](try Data(contentsOf: source))
        let info = try ImageDecoding.info(Data(bytes))
        XCTAssertEqual([info.width, info.height, info.orientation], [40, 80, 1])
        let file = try PNGFile(bytes)
        XCTAssertFalse(file.chunks.contains { ["eXIf", "iTXt", "tEXt", "zTXt"].contains($0.type) })
        XCTAssertEqual(file.iccProfile, Fixture.icc)
        let pixels = try ImageDecoding.decode(Data(bytes))
        XCTAssertEqual(Fixture.pixel(pixels, 0, 0).a, 0)
    }

    func testPNGWithoutOrientationKeepsItsPixelsAndAnimation() throws {
        let source = root.appendingPathComponent("plain.png")
        let png = Fixture.png(Fixture.noise(30, 20))
        try Fixture.withChunks(png, [("tEXt", Array("Comment\0private".utf8)), ("tIME", [7, 234, 1, 1, 0, 0, 0])])
            .write(to: source)
        XCTAssertTrue(try MetadataStripper.strip(source))
        XCTAssertEqual([UInt8](try Data(contentsOf: source)), png)
    }

    func testJPEGStripsPhotoshopIPTCBlockThumbnailsAndTrailingData() throws {
        let source = root.appendingPathComponent("from-instagram.jpg")
        let iptc: [UInt8] = [0x1C, 0x02, 0x67, 0x00, 0x0B] + Array("FBMD-private".utf8)
        let length: [UInt8] = withUnsafeBytes(of: UInt32(iptc.count).bigEndian, Array.init)
        var irb: [UInt8] = Array("8BIM".utf8)
        irb += [0x04, 0x04, 0, 0]
        irb += length
        irb += iptc + [0]
        var image = Fixture.segment(try Fixture.jpeg(Fixture.solid(40, 40, (255, 0, 0))), marker: 0xED,
                                    payload: Array("Photoshop 3.0\0".utf8) + irb)
        image += Array("trailing-private".utf8)
        try image.write(to: source)
        XCTAssertTrue(try MetadataStripper.strip(source))
        let bytes = [UInt8](try Data(contentsOf: source))
        XCTAssertNil(bytes.firstRange(of: Array("FBMD".utf8)))
        XCTAssertNil(bytes.firstRange(of: Array("trailing".utf8)))
        XCTAssertEqual(bytes.suffix(2), [0xFF, 0xD9])
    }

    func testSweepSkipsGeneratedVariants() {
        XCTAssertTrue(MetadataStripper.isVariant("photo@800w.jpg"))
        XCTAssertFalse(MetadataStripper.isVariant("photo.jpg"))
        XCTAssertFalse(MetadataStripper.isVariant("me@home.jpg"))
    }

    func testFailedWriteLeavesOriginalUnchanged() throws {
        let directory = root.appendingPathComponent("locked")
        let source = directory.appendingPathComponent("photo.jpg")
        try Fixture.withEXIF(Fixture.jpeg(Fixture.solid(80, 40, (255, 0, 0))), orientation: nil, description: "private").write(to: source)
        let before = try Fixture.digest(source)
        // A read-only folder: the temporary file can't be created.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        XCTAssertThrowsError(try MetadataStripper.strip(source))
        XCTAssertEqual(try Fixture.digest(source), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["photo.jpg"])
    }

    func testCommandReportsFailureForCorruptAndMissingImages() throws {
        let broken = root.appendingPathComponent("broken.jpg")
        try Data("not an image".utf8).write(to: broken)
        XCTAssertEqual(MetadataStripper.run(paths: [broken.path]), 1)
        XCTAssertEqual(MetadataStripper.run(paths: [root.appendingPathComponent("missing.jpg").path]), 1)
    }

    // MARK: The pre-commit hook

    /// A scratch git repo whose Scripts/site is a stub that records its
    /// arguments (NUL-separated) and fails when asked to.
    func hookRepo() throws -> URL {
        let repo = try Fixture.temporaryDirectory(self)
        try git(repo, "init", "-q")
        let stub = repo.appendingPathComponent("stub-site")
        try """
            #!/bin/bash
            printf '%s\\0' "$@" > "$(dirname "$0")/stub-args"
            [[ -f "$(dirname "$0")/stub-fail" ]] && { echo "error processing" >&2; exit 1; }
            exit 0
            """.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return repo
    }

    @discardableResult
    func git(_ repo: URL, _ arguments: String...) throws -> String {
        try shell(["git", "-c", "user.name=t", "-c", "user.email=t@t"] + arguments, in: repo).output
    }

    func shell(_ arguments: [String], in directory: URL, environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    func runHook(_ repo: URL) throws -> (status: Int32, output: String) {
        try shell(["bash", Repo.root.appendingPathComponent("Scripts/hooks/pre-commit").path], in: repo,
                  environment: ["SITE_TOOL": repo.appendingPathComponent("stub-site").path])
    }

    func stubArguments(_ repo: URL) throws -> [String] {
        let data = try Data(contentsOf: repo.appendingPathComponent("stub-args"))
        return String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    func testHookPassesAwkwardFilenamesAndStopsOnFailure() throws {
        let repo = try hookRepo()
        XCTAssertEqual(try runHook(repo).status, 0)  // nothing staged
        let asset = repo.appendingPathComponent("Assets/bad image\nname.jpg")
        try Data("not an image".utf8).write(to: asset, creatingDirectories: true)
        try git(repo, "add", "Assets")
        try Data().write(to: repo.appendingPathComponent("stub-fail"))
        let result = try runHook(repo)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("stripping EXIF from 1 staged image"), result.output)
        XCTAssertTrue(result.output.contains("error processing"))
        XCTAssertEqual(try stubArguments(repo), ["strip", "Assets/bad image\nname.jpg"])
    }

    func testHookStripsRenamedAndModifiedImage() throws {
        let repo = try hookRepo()
        let old = repo.appendingPathComponent("Assets/old.jpg")
        let photo = try Fixture.jpeg(Fixture.solid(64, 64, (255, 0, 0)))
        try photo.write(to: old)
        try git(repo, "add", "Assets")
        try git(repo, "commit", "-q", "-m", "clean", "--no-verify")
        let new = repo.appendingPathComponent("Assets/new.jpg")
        try FileManager.default.moveItem(at: old, to: new)
        try Fixture.withEXIF(photo, orientation: nil, description: "private").write(to: new)
        try git(repo, "add", "-A", "Assets")
        XCTAssertTrue(try git(repo, "diff", "--cached", "--name-status", "-M").hasPrefix("R"))
        let result = try runHook(repo)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try stubArguments(repo), ["strip", "Assets/new.jpg"])
    }

    func testHookRefusesImagesWithUnstagedChanges() throws {
        let repo = try hookRepo()
        let image = repo.appendingPathComponent("Assets/a.png")
        try Fixture.png(Fixture.solid(4, 4, (0, 0, 0))).write(to: image)
        try git(repo, "add", "Assets")
        try Fixture.png(Fixture.solid(4, 4, (255, 0, 0))).write(to: image)
        let result = try runHook(repo)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("has unstaged changes"), result.output)
    }
}
