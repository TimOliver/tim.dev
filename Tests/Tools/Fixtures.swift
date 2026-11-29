// Builders for the image files the tools tests need: noise and flat images,
// EXIF and text metadata, palette PNGs and animations, written by hand or by
// the tools' own encoders.

import CoreGraphics
import Foundation
import ImageIO
@testable import SiteTools
import UniformTypeIdentifiers
import XCTest

enum Fixture {
    /// The system's sRGB ICC profile.
    static let icc: [UInt8] = [UInt8](CGColorSpace(name: CGColorSpace.sRGB)!.copyICCData()! as Data)

    static func temporaryDirectory(_ test: XCTestCase) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("site-tools-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Grey-ish random noise (like Pillow's effect_noise), seeded.
    static func noise(_ width: Int, _ height: Int, spread: Double = 70, alpha: Bool = false, seed: UInt64 = 1) -> Bitmap {
        var rng = SplitMix64(seed: seed)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            for c in 0..<3 {
                // A sum of uniforms approximates the Gaussian Pillow uses.
                let g = (rng.unit() + rng.unit() + rng.unit() - 1.5) * 2 * spread / 1.0
                pixels[i * 4 + c] = UInt8(max(0, min(255, 128 + g)))
            }
        }
        return Bitmap(width: width, height: height, pixels: pixels, hasAlpha: alpha)
    }

    static func solid(_ width: Int, _ height: Int, _ colour: (UInt8, UInt8, UInt8), alpha: Bool = false) -> Bitmap {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) { pixels[i * 4] = colour.0; pixels[i * 4 + 1] = colour.1; pixels[i * 4 + 2] = colour.2 }
        return Bitmap(width: width, height: height, pixels: pixels, hasAlpha: alpha)
    }

    static func setPixel(_ bitmap: inout Bitmap, _ x: Int, _ y: Int, _ rgba: (UInt8, UInt8, UInt8, UInt8)) {
        let i = (y * bitmap.width + x) * 4
        bitmap.pixels[i] = rgba.0; bitmap.pixels[i + 1] = rgba.1; bitmap.pixels[i + 2] = rgba.2; bitmap.pixels[i + 3] = rgba.3
    }

    static func jpeg(_ bitmap: Bitmap, quality: Int = 95, full: Bool = false, icc: [UInt8]? = nil, progressive: Bool = false) throws -> [UInt8] {
        var b = bitmap
        b.iccProfile = icc
        return try JPEGEncoder.encode(b, quality: quality, chroma: full ? .full : .subsampled, progressive: progressive)
    }

    static func png(_ bitmap: Bitmap, icc: [UInt8]? = nil) -> [UInt8] {
        var b = bitmap
        b.iccProfile = icc
        return PNGEncoder.encode(b)
    }

    /// A little-endian TIFF block with Orientation (274) and optionally an
    /// ImageDescription (270), as carried in EXIF.
    static func tiff(orientation: Int?, description: String? = nil) -> [UInt8] {
        var entries: [(tag: UInt16, type: UInt16, count: UInt32, value: [UInt8])] = []
        if let description { entries.append((270, 2, UInt32(description.utf8.count + 1), Array(description.utf8) + [0])) }
        if let orientation { entries.append((274, 3, 1, [UInt8(orientation), 0, 0, 0])) }
        var out: [UInt8] = [0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00]
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> ($0 * 8) & 0xFF) } }
        out += le16(entries.count)
        var extra: [UInt8] = []
        let dataStart = 8 + 2 + entries.count * 12 + 4
        for entry in entries {
            out += le16(Int(entry.tag)) + le16(Int(entry.type)) + le32(Int(entry.count))
            if entry.value.count <= 4 {
                out += entry.value + [UInt8](repeating: 0, count: 4 - entry.value.count)
            } else {
                out += le32(dataStart + extra.count)
                extra += entry.value
            }
        }
        return out + le32(0) + extra
    }

    /// `jpeg` with an EXIF APP1 segment spliced in after SOI.
    static func withEXIF(_ jpeg: [UInt8], orientation: Int?, description: String? = nil) -> [UInt8] {
        segment(jpeg, marker: 0xE1, payload: Array("Exif\0\0".utf8) + tiff(orientation: orientation, description: description))
    }

    /// `jpeg` with an extra marker segment after SOI.
    static func segment(_ jpeg: [UInt8], marker: UInt8, payload: [UInt8]) -> [UInt8] {
        let length = payload.count + 2
        return Array(jpeg[0..<2]) + [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)] + payload + Array(jpeg[2...])
    }

    /// `png` with extra chunks inserted after IHDR.
    static func withChunks(_ png: [UInt8], _ chunks: [(String, [UInt8])]) throws -> [UInt8] {
        let file = try PNGFile(png)
        return PNGFile.signature + file.chunks[0].bytes + chunks.flatMap { PNGFile.chunk($0.0, $0.1) }
            + file.chunks.dropFirst().flatMap(\.bytes)
    }

    /// An 8-bit palette PNG (colour type 3) from palette indices, with an
    /// optional tRNS (alpha per palette entry) and iCCP.
    static func palettePNG(width: Int, height: Int, palette: [(UInt8, UInt8, UInt8)], alphas: [UInt8]? = nil,
                           icc: [UInt8]? = nil, index: (Int, Int) -> UInt8) -> [UInt8] {
        var header = withUnsafeBytes(of: UInt32(width).bigEndian, Array.init)
        header += withUnsafeBytes(of: UInt32(height).bigEndian, Array.init) + [8, 3, 0, 0, 0]
        var raw: [UInt8] = []
        for y in 0..<height {
            raw.append(0)
            for x in 0..<width { raw.append(index(x, y)) }
        }
        var out = PNGFile.signature + PNGFile.chunk("IHDR", header)
        if let icc { out += PNGFile.chunk("iCCP", Array("ICC".utf8) + [0, 0] + deflate(icc)) }
        out += PNGFile.chunk("PLTE", palette.flatMap { [$0.0, $0.1, $0.2] })
        if let alphas { out += PNGFile.chunk("tRNS", alphas) }
        return out + PNGFile.chunk("IDAT", deflate(raw)) + PNGFile.chunk("IEND", [])
    }

    /// A two-frame animation (GIF or APNG) written by ImageIO.
    static func animation(_ type: UTType, frames: [Bitmap]) throws -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames.count, nil)!
        let key = type == .gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyPNGDictionary
        let delay = type == .gif ? kCGImagePropertyGIFDelayTime : kCGImagePropertyAPNGDelayTime
        let loop = type == .gif ? kCGImagePropertyGIFLoopCount : kCGImagePropertyAPNGLoopCount
        CGImageDestinationSetProperties(destination, [key: [loop: 0]] as CFDictionary)
        for frame in frames {
            CGImageDestinationAddImage(destination, cgImage(frame), [key: [delay: 0.1]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw ToolError("couldn't write the animation") }
        return data as Data
    }

    static func cgImage(_ bitmap: Bitmap) -> CGImage {
        var premultiplied = bitmap
        premultiplied.premultiply()
        let provider = CGDataProvider(data: Data(premultiplied.pixels) as CFData)!
        return CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bitmap.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func decode(_ url: URL) throws -> Bitmap { try ImageDecoding.decode(Data(contentsOf: url)) }

    static func pixel(_ bitmap: Bitmap, _ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let i = (y * bitmap.width + x) * 4
        return (bitmap.pixels[i], bitmap.pixels[i + 1], bitmap.pixels[i + 2], bitmap.pixels[i + 3])
    }

    static func digest(_ url: URL) throws -> String { sha256Hex(try Data(contentsOf: url)) }
}

extension Data {
    func write(to url: URL, creatingDirectories: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(to: url)
    }
}

extension Array where Element == UInt8 {
    func write(to url: URL) throws { try Data(self).write(to: url, creatingDirectories: true) }
}
