// Regressions for responsive media generation.

import Foundation
@testable import SiteTools
import UniformTypeIdentifiers
import XCTest

final class MediaPipelineTests: XCTestCase {
    var root: URL!
    var posts: URL!
    var media: MediaPipeline!

    override func setUpWithError() throws {
        root = try Fixture.temporaryDirectory(self)
        posts = root.appendingPathComponent("Assets/img/posts")
        try FileManager.default.createDirectory(at: posts, withIntermediateDirectories: true)
        media = MediaPipeline(root: root)
    }

    func build(_ pipeline: MediaPipeline? = nil) throws -> [String: [String: Any]] {
        try (pipeline ?? media).run()
        let data = try Data(contentsOf: media.manifestURL)
        return try JSONSerialization.jsonObject(with: data) as! [String: [String: Any]]
    }

    func file(_ name: String) -> URL { posts.appendingPathComponent(name) }

    func srcset(_ entry: [String: Any]?) -> [(url: String, width: String)] {
        (entry?["srcset"] as? String ?? "").components(separatedBy: ", ").map {
            let parts = $0.split(separator: " ")
            return (String(parts[0]), String(parts[1]))
        }
    }

    func testJPEGCandidatesHaveRealDimensionsProfilesAndPreserveOriginal() throws {
        let source = file("photo.jpg")
        try Fixture.jpeg(Fixture.noise(1000, 600), quality: 95, icc: Fixture.icc).write(to: source)
        let before = try Fixture.digest(source)
        let entry = try build()["/img/posts/photo.jpg"]!
        XCTAssertEqual(entry["width"] as? Int, 1000)
        XCTAssertEqual(entry["height"] as? Int, 600)
        XCTAssertEqual(try Fixture.digest(source), before)
        XCTAssertTrue((entry["lqip"] as! String).hasPrefix("data:image/png;base64,"))
        let candidates = srcset(entry)
        XCTAssertEqual(candidates.map(\.width), ["400w", "800w", "1000w"])
        for candidate in candidates.dropLast() {
            let path = media.assets.appendingPathComponent(String(candidate.url.dropFirst()))
            let bytes = [UInt8](try Data(contentsOf: path))
            XCTAssertEqual(try ImageDecoding.info(Data(bytes)).width, Int(candidate.width.dropLast()))
            let jpeg = try JPEGFile(bytes)
            XCTAssertEqual(jpeg.iccProfile, Fixture.icc)
            XCTAssertFalse(jpeg.segments.contains { $0.marker == 0xE1 }, "no EXIF")
            XCTAssertLessThan(path.fileSize, source.fileSize)
        }
    }

    func testGIFAndAPNGKeepOriginalAnimation() throws {
        let frames = [Fixture.solid(900, 500, (255, 0, 0), alpha: true), Fixture.solid(900, 500, (0, 0, 255), alpha: true)]
        for (ext, type) in [("gif", UTType.gif), ("png", UTType.png)] {
            let source = file("animation.\(ext)")
            try Fixture.animation(type, frames: frames).write(to: source, creatingDirectories: true)
            let before = try Fixture.digest(source)
            let entry = try build()["/img/posts/animation.\(ext)"]!
            XCTAssertEqual(entry["srcset"] as? String, "/img/posts/animation.\(ext) 900w")
            XCTAssertEqual(entry["width"] as? Int, 900)
            XCTAssertEqual(entry["height"] as? Int, 500)
            XCTAssertEqual(try Fixture.digest(source), before)
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: posts.path).filter { $0.hasPrefix("animation@") }
            XCTAssertEqual(leftovers, [])
            XCTAssertEqual(try ImageDecoding.info(Data(contentsOf: source)).frameCount, 2)
        }
    }

    func testPNGVariantsPreserveAlpha() throws {
        let source = file("screen.png")
        var image = Fixture.noise(900, 500, alpha: true)
        Fixture.setPixel(&image, 0, 0, (0, 0, 0, 0))
        try Fixture.png(image, icc: Fixture.icc).write(to: source)
        _ = try build()
        let resized = file("screen@400w.png")
        let bitmap = try Fixture.decode(resized)
        XCTAssertTrue(bitmap.hasAlpha)
        XCTAssertLessThan(Fixture.pixel(bitmap, 0, 0).a, 255)
        XCTAssertEqual(try PNGFile([UInt8](Data(contentsOf: resized))).iccProfile, Fixture.icc)
    }

    func testRebuildReusesVariantsAndPrunesAfterReplacingSource() throws {
        let source = file("photo.jpg")
        try Fixture.jpeg(Fixture.noise(1000, 600)).write(to: source)
        let first = try build()
        let variant = file("photo@800w.jpg")
        let modified = try variant.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        XCTAssertEqual(NSDictionary(dictionary: try build()), NSDictionary(dictionary: first))
        XCTAssertEqual(try variant.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
        try Fixture.jpeg(Fixture.solid(300, 150, (255, 0, 0))).write(to: source)
        let entry = try build()["/img/posts/photo.jpg"]!
        XCTAssertEqual(entry["srcset"] as? String, "/img/posts/photo.jpg 300w")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: posts.path).filter { $0.hasPrefix("photo@") }, [])
        XCTAssertTrue(source.isFile)
    }

    func testVariantsFollowSourceBytesNotModificationTimes() throws {
        let source = file("photo.jpg")
        try Fixture.jpeg(Fixture.noise(1000, 600)).write(to: source)
        _ = try build()
        let variant = file("photo@800w.jpg")
        let built = try Data(contentsOf: variant)
        let modified = try variant.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        // A fresh checkout: every source looks newer, but nothing changed.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: source.path)
        _ = try build()
        XCTAssertEqual(try variant.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
        // A replacement dated in the past is still a new picture.
        try Fixture.jpeg(Fixture.solid(1000, 600, (0, 0, 255))).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: source.path)
        _ = try build()
        XCTAssertNotEqual(try Data(contentsOf: variant), built)
        XCTAssertGreaterThan(Fixture.pixel(try Fixture.decode(variant), 10, 10).b, 200)
    }

    func testRejectedVariantsAreRememberedNotReEncoded() throws {
        // A small q80 photo: its only candidate, a full-width re-encode, can't
        // beat the original by 20%, so it's rejected - and that verdict is
        // remembered rather than re-encoded on every build.
        let source = file("small.jpg")
        try Fixture.jpeg(Fixture.noise(300, 200), quality: 80).write(to: source)
        var widths: [Int] = []
        var spying = media!
        spying.onEncode = { widths.append($0) }
        let first = try build(spying)["/img/posts/small.jpg"]!
        XCTAssertEqual(first["srcset"] as? String, "/img/posts/small.jpg 300w")
        XCTAssertEqual(widths, [300])
        XCTAssertFalse(file("small@300w.jpg").isFile)
        XCTAssertEqual(NSDictionary(dictionary: try build(spying)["/img/posts/small.jpg"]!), NSDictionary(dictionary: first))
        XCTAssertEqual(widths, [300], "not re-encoded")
    }

    func testManifestMatchesEXIFOrientedOriginalWithoutModifyingIt() throws {
        let source = file("portrait.jpg")
        try Fixture.withEXIF(Fixture.jpeg(Fixture.solid(1000, 600, (255, 0, 0))), orientation: 6).write(to: source)
        let before = try Fixture.digest(source)
        let entry = try build()["/img/posts/portrait.jpg"]!
        XCTAssertEqual(entry["width"] as? Int, 600)
        XCTAssertEqual(entry["height"] as? Int, 1000)
        let top = srcset(entry).last!
        XCTAssertEqual(top.width, "600w")
        let info = try ImageDecoding.info(Data(contentsOf: media.assets.appendingPathComponent(String(top.url.dropFirst()))))
        let swaps = info.orientation >= 5
        XCTAssertEqual(swaps ? [info.height, info.width] : [info.width, info.height], [600, 1000])
        XCTAssertEqual(try Fixture.digest(source), before)
    }

    func testHeavyOriginalGetsAFullWidthReencode() throws {
        let source = file("render.jpg")
        try Fixture.jpeg(Fixture.noise(1032, 600, spread: 60), quality: 100, full: true).write(to: source)
        let before = try Fixture.digest(source)
        let top = srcset(try build()["/img/posts/render.jpg"]!).last!
        XCTAssertEqual(top.url, "/img/posts/render@1032w.jpg")
        XCTAssertEqual(top.width, "1032w")
        XCTAssertLessThan(Double(file("render@1032w.jpg").fileSize), Double(source.fileSize) * 0.8)
        XCTAssertEqual(try Fixture.digest(source), before)
    }

    func testFullChromaJPEGSourcesKeepFullChroma() throws {
        let source = file("hero.jpg")
        try Fixture.jpeg(Fixture.noise(1000, 600), quality: 100, full: true).write(to: source)
        _ = try build()
        XCTAssertTrue(try JPEGFile([UInt8](Data(contentsOf: file("hero@400w.jpg")))).isFullChroma)
    }

    func testOpaquePNGPhotoGetsJPEGVariantsButFlatPNGStaysPNG() throws {
        try Fixture.png(Fixture.noise(900, 500, spread: 60)).write(to: file("photo.png"))
        var flat = Fixture.solid(900, 500, (255, 255, 255))
        for x in stride(from: 0, to: 900, by: 60) {
            for y in 0..<500 { Fixture.setPixel(&flat, x, y, (0, 0, 0, 255)); Fixture.setPixel(&flat, x + 1, y, (0, 0, 0, 255)) }
        }
        try Fixture.png(flat).write(to: file("flat.png"))
        let manifest = try build()
        XCTAssertTrue((manifest["/img/posts/photo.png"]!["srcset"] as! String).contains("/img/posts/photo@400w.jpg 400w"))
        XCTAssertFalse(file("photo@400w.png").isFile)
        XCTAssertTrue((manifest["/img/posts/flat.png"]!["srcset"] as! String).contains("/img/posts/flat@400w.png 400w"))
        XCTAssertFalse(file("flat@400w.jpg").isFile)
    }

    func testCorruptSourceDoesNotReplacePreviousManifest() throws {
        try Data("{\"previous\": true}\n".utf8).write(to: media.manifestURL)
        try Data("not an image".utf8).write(to: file("broken.jpg"))
        XCTAssertThrowsError(try media.run())
        XCTAssertEqual(try String(contentsOf: media.manifestURL, encoding: .utf8), "{\"previous\": true}\n")
    }

    func testRejectsFilenamesThatBreakSrcset() throws {
        for name in ["Screen Shot.png", "a,b.png", "icon@2x.png"] {
            let directory = try Fixture.temporaryDirectory(self)
            let image = directory.appendingPathComponent("Assets/img/posts/\(name)")
            try Fixture.png(Fixture.solid(10, 10, (0, 0, 0))).write(to: image)
            if name.contains("@") {
                // A hand-made @2x isn't mistaken for a variant; it's refused.
                XCTAssertFalse(MediaPipeline.isVariant(image))
            }
            XCTAssertThrowsError(try MediaPipeline(root: directory).run(), name)
        }
    }

    func testManifestKeepsPythonsJSONFormat() {
        let json = JSON.object(["b": .object(["width": .int(3), "lqip": .string("é/x")]), "a": .object([:])])
        XCTAssertEqual(String(decoding: json.pretty, as: UTF8.self),
                       "{\n  \"a\": {},\n  \"b\": {\n    \"lqip\": \"\\u00e9/x\",\n    \"width\": 3\n  }\n}\n")
    }
}

final class EncoderTests: XCTestCase {
    func testJPEGQualityTablesMatchLibjpeg() {
        // libjpeg's quality 50 is the Annex K table itself; 100 is all ones.
        XCTAssertEqual(Array(JPEGEncoder.table([Int](repeating: 16, count: 64), 50).prefix(3)), [16, 16, 16])
        XCTAssertEqual(Set(JPEGEncoder.table([Int](repeating: 99, count: 64), 100)), [1])
        XCTAssertEqual(JPEGEncoder.table([Int](repeating: 16, count: 64), 80)[0], 6)  // (16 * 40 + 50) / 100
    }

    /// A smooth test card (gradients and soft blobs), more photo-like than noise.
    static func card(_ width: Int, _ height: Int) -> Bitmap {
        var bitmap = Fixture.solid(width, height, (0, 0, 0))
        for y in 0..<height {
            for x in 0..<width {
                let u = Double(x) / Double(width), v = Double(y) / Double(height)
                let r = 128 + 100 * sin(u * 7), g = 255 * v, b = 128 + 90 * cos((u + v) * 5)
                Fixture.setPixel(&bitmap, x, y, (UInt8(r), UInt8(g), UInt8(b), 255))
            }
        }
        return bitmap
    }

    func testJPEGRoundTripsAreCloseAndUnbiasedInEveryLayout() throws {
        let source = Self.card(256, 128)
        for (full, progressive) in [(true, false), (true, true), (false, false), (false, true)] {
            let decoded = try ImageDecoding.decode(Data(Fixture.jpeg(source, quality: 95, full: full, progressive: progressive)))
            var error = 0.0, bias = 0.0
            for i in stride(from: 0, to: source.pixels.count, by: 4) {
                for c in 0..<3 {
                    let d = Double(decoded.pixels[i + c]) - Double(source.pixels[i + c])
                    error += d * d
                    bias += d
                }
            }
            let n = Double(source.width * source.height * 3)
            let label = "full chroma \(full), progressive \(progressive)"
            XCTAssertGreaterThan(10 * log10(255 * 255 / (error / n)), 40, "PSNR, \(label)")
            XCTAssertLessThan(abs(bias / n), full ? 0.15 : 0.3, "mean error (swift-jpeg's own RGB conversion truncates), \(label)")
        }
    }

    /// ImageIO's decode is the old reference. In 4:2:0 its chroma upsampling
    /// differs (by up to ~11 levels on this card), so compare each against the
    /// source rather than against each other.
    func testJPEGDecodeIsAtLeastAsFaithfulAsImageIO() throws {
        let source = Self.card(97, 31)  // odd sizes exercise the upsampler's edges
        func error(_ b: Bitmap) -> (mean: Double, worst: Int) {
            var sum = 0, worst = 0
            for i in 0..<b.pixels.count where i % 4 != 3 {
                let d = abs(Int(b.pixels[i]) - Int(source.pixels[i]))
                sum += d
                worst = max(worst, d)
            }
            return (Double(sum) / Double(source.width * source.height * 3), worst)
        }
        for full in [true, false] {
            let data = Data(try Fixture.jpeg(source, quality: 90, full: full, icc: Fixture.icc))
            let ours = try ImageDecoding.decode(data), theirs = try ImageDecoding.decodeWithImageIO(data)
            XCTAssertEqual(ours.width, theirs.width)
            XCTAssertEqual(ours.height, theirs.height)
            XCTAssertFalse(ours.hasAlpha)
            XCTAssertEqual(ours.iccProfile, theirs.iccProfile)
            let (a, b) = (error(ours), error(theirs))
            XCTAssertLessThanOrEqual(a.mean, b.mean + 0.02, "mean error, full chroma \(full)")
            XCTAssertLessThanOrEqual(a.worst, b.worst, "worst error, full chroma \(full)")
        }
    }

    func testPNGRoundTripIsExact() throws {
        var source = Fixture.noise(97, 31, alpha: true)
        Fixture.setPixel(&source, 3, 3, (10, 20, 30, 0))
        let decoded = try ImageDecoding.decode(Data(Fixture.png(source)))
        XCTAssertEqual(decoded.pixels, source.pixels)
        XCTAssertTrue(decoded.hasAlpha)
    }

    func testOrientationMatchesEXIFMeaning() {
        // 2x1: red, blue. Orientation 6 (rotate 90 clockwise to display)
        // shows red on top.
        var bitmap = Fixture.solid(2, 1, (255, 0, 0))
        Fixture.setPixel(&bitmap, 1, 0, (0, 0, 255, 255))
        let rotated = bitmap.oriented(6)
        XCTAssertEqual([rotated.width, rotated.height], [1, 2])
        XCTAssertEqual(Fixture.pixel(rotated, 0, 0).r, 255)
        let counter = bitmap.oriented(8)
        XCTAssertEqual(Fixture.pixel(counter, 0, 0).b, 255)
    }
}

/// Bitmap.resized: Lanczos-3, filtered premultiplied.
final class ResamplerTests: XCTestCase {
    func filled(_ width: Int, _ height: Int, _ rgba: [UInt8], alpha: Bool) -> Bitmap {
        Bitmap(width: width, height: height, pixels: Array([[UInt8]](repeating: rgba, count: width * height).joined()),
               hasAlpha: alpha)
    }

    func testFlatColourStaysFlat() {
        for (w, h) in [(5, 4), (40, 3), (1, 1), (31, 77)] {
            let out = filled(24, 18, [200, 120, 40, 255], alpha: false).resized(width: w, height: h)
            XCTAssertEqual([out.width, out.height], [w, h])
            XCTAssertEqual(Set(out.pixels), [200, 120, 40, 255])
        }
    }

    func testDownscaleAveragesStripes() {
        // One-pixel black and white columns shrink to a mid grey overall.
        var stripes = filled(16, 4, [0, 0, 0, 255], alpha: false)
        for y in 0..<4 { for x in stride(from: 1, to: 16, by: 2) { for c in 0..<3 { stripes.pixels[(y * 16 + x) * 4 + c] = 255 } } }
        let out = stripes.resized(width: 4, height: 4)
        let reds = stride(from: 0, to: out.pixels.count, by: 4).map { Double(out.pixels[$0]) }
        XCTAssertEqual(reds.reduce(0, +) / Double(reds.count), 127.5, accuracy: 3)
        XCTAssertTrue(reds.allSatisfy { (64...192).contains($0) })
    }

    /// Colour hiding under fully clear pixels must not tint the visible ones.
    func testClearPixelsDoNotBleed() {
        var image = filled(8, 8, [255, 0, 0, 0], alpha: true)  // invisible red
        for y in 0..<8 { for x in 4..<8 { image.pixels.replaceSubrange((y * 8 + x) * 4..<(y * 8 + x) * 4 + 4, with: [0, 0, 255, 255]) } }
        let out = image.resized(width: 4, height: 4)
        for i in stride(from: 0, to: out.pixels.count, by: 4) where out.pixels[i + 3] > 0 {
            XCTAssertEqual(out.pixels[i], 0, "red leaked at \(i / 4)")
        }
    }

    func testUpscaleKeepsCornersAndRange() {
        var image = filled(3, 3, [0, 0, 0, 255], alpha: false)
        image.pixels.replaceSubrange(0..<4, with: [255, 255, 255, 255])
        let out = image.resized(width: 9, height: 9)
        XCTAssertGreaterThan(out.pixels[0], 200)       // the white corner stays white
        XCTAssertLessThan(out.pixels[(9 * 9 - 1) * 4], 20)  // the far corner stays black
    }
}
