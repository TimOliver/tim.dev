// The two image encoders, kept together so they can be swapped as a unit.
//
// Why not ImageIO's own encoders:
// - JPEG: its quality scale isn't libjpeg's (0.75 is roughly libjpeg q92),
//   so the existing q80 variants would need a PSNR-matched mapping. It is
//   always 4:2:0 below 1.0 (no 4:4:4 for the heroes), and it writes the
//   standard Huffman tables. At matched PSNR it's within a few percent of
//   libjpeg-turbo with default tables, but 4-8% larger than optimised
//   progressive output on photos and ~15% larger on flat/line art.
// - PNG: 24-50% larger than Pillow's `optimize=True` (a lossless format,
//   so that size comparison is direct).
// So:
//
// - JPEG: swift-jpeg, given libjpeg's standard quality tables (the quality
//   numbers mean what they meant under Pillow), progressive like libjpeg's
//   default script, with optimal Huffman tables. Within ~2% of Pillow's size
//   and PSNR at q80-q97. The RGB -> YCbCr step is done here with rounding:
//   swift-jpeg's own conversion truncates, biasing every pixel ~0.4 levels.
//   swift-jpeg assigns table slots and orders its output by iterating
//   dictionaries, so its bytes vary between processes unless Swift's hashing
//   is deterministic: the `site` tool relaunches itself with
//   SWIFT_DETERMINISTIC_HASHING=1 for that reason (deploys rely on two builds
//   of a commit being byte-identical).
// - PNG: libpng's adaptive filter choice per row, then the system zlib at
//   level 9 with Z_FILTERED. Within ~2% of Pillow's `optimize=True`.

import Foundation
import JPEG

enum JPEGEncoder {
    enum Chroma { case subsampled, full }  // 4:2:0 or 4:4:4

    /// `quality` is libjpeg's 1-100 scale. `tables` replaces it with explicit
    /// quantization tables in zigzag order (luma, chroma), to re-encode with a
    /// source file's own.
    static func encode(_ bitmap: Bitmap, quality: Int, chroma: Chroma, progressive: Bool = true,
                       tables: (luma: [UInt16], chroma: [UInt16])? = nil) throws -> [UInt8] {
        let y: JPEG.Component.Key = 1, cb: JPEG.Component.Key = 2, cr: JPEG.Component.Key = 3
        let factor = chroma == .full ? (1, 1) : (2, 2)
        let scans: [JPEG.Header.Scan]
        if progressive {
            // libjpeg's jpeg_simple_progression for YCbCr.
            scans = [
                .progressive((y, \.0), (cb, \.1), (cr, \.1), bits: 1...),
                .progressive((y, \.0), band: 1 ..< 6, bits: 2...),
                .progressive((cr, \.1), band: 1 ..< 64, bits: 1...),
                .progressive((cb, \.1), band: 1 ..< 64, bits: 1...),
                .progressive((y, \.0), band: 6 ..< 64, bits: 2...),
                .progressive((y, \.0), band: 1 ..< 64, bit: 1),
                .progressive(y, cb, cr, bit: 0),
                .progressive((cr, \.1), band: 1 ..< 64, bit: 0),
                .progressive((cb, \.1), band: 1 ..< 64, bit: 0),
                .progressive((y, \.0), band: 1 ..< 64, bit: 0),
            ]
        } else {
            // One interleaved scan, as libjpeg writes. (Separate luma and
            // chroma scans let swift-jpeg hand the chroma table the luma
            // table's slot once the luma scan ends, which ImageIO decodes
            // with the wrong table.)
            scans = [.sequential((y, \.0, \.0), (cb, \.1, \.1), (cr, \.1, \.1))]
        }
        let layout = JPEG.Layout<JPEG.Common>(
            format: .ycc8,
            process: progressive ? .progressive(coding: .huffman, differential: false) : .baseline,
            components: [y: (factor: factor, qi: 0), cb: (factor: (1, 1), qi: 1), cr: (factor: (1, 1), qi: 1)],
            scans: scans)

        var metadata: [JPEG.Metadata] = [.jfif(JPEG.JFIF(version: .v1_1, density: (1, 1, .inches)))]
        if let profile = bitmap.iccProfile {
            metadata += JPEGFile.iccSegments(profile).map { .application(2, data: $0) }
        }

        var pixels: [JPEG.YCbCr] = []
        pixels.reserveCapacity(bitmap.width * bitmap.height)
        bitmap.pixels.withUnsafeBufferPointer { p in
            for i in stride(from: 0, to: p.count, by: 4) {
                let r = Float(p[i]), g = Float(p[i + 1]), b = Float(p[i + 2])
                pixels.append(JPEG.YCbCr(
                    y: clamp(0.299 * r + 0.587 * g + 0.114 * b),
                    cb: clamp(128 - 0.168_736 * r - 0.331_264 * g + 0.5 * b),
                    cr: clamp(128 + 0.5 * r - 0.418_688 * g - 0.081_312 * b)))
            }
        }
        let image = JPEG.Data.Rectangular<JPEG.Common>.pack(
            size: (bitmap.width, bitmap.height), layout: layout, metadata: metadata, pixels: pixels)
        let quanta = tables ?? (table(lumaBase, quality), table(chromaBase, quality))
        let spectral = image.decomposed().fdct(quanta: [0: quanta.luma, 1: quanta.chroma])
        var output = ByteSink()
        try spectral.compress(stream: &output)
        return output.bytes
    }

    private static func clamp(_ value: Float) -> UInt8 { UInt8(max(0, min(255, value.rounded()))) }

    // ITU T.81 Annex K tables (natural order), scaled as libjpeg does.
    private static let lumaBase: [Int] = [
        16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55,
        14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
        49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
    ]
    private static let chromaBase: [Int] = [
        17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
        24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    ] + Array(repeating: 99, count: 32)
    private static let zigzag: [Int] = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    ]

    /// libjpeg's jpeg_quality_scaling, then baseline-clamped to 1...255, in zigzag order.
    static func table(_ base: [Int], _ quality: Int) -> [UInt16] {
        let q = max(1, min(100, quality))
        let scale = q < 50 ? 5000 / q : 200 - 2 * q
        return zigzag.map { UInt16(max(1, min(255, (base[$0] * scale + 50) / 100))) }
    }
}

/// An in-memory destination for swift-jpeg.
private struct ByteSink: JPEG.Bytestream.Destination {
    var bytes: [UInt8] = []
    mutating func write(_ data: [UInt8]) -> Void? {
        bytes += data
        return ()
    }
}

enum PNGEncoder {
    /// An 8-bit RGB or RGBA PNG (RGBA when the bitmap `hasAlpha`), with the
    /// bitmap's ICC profile and no other metadata.
    static func encode(_ bitmap: Bitmap) -> [UInt8] {
        let channels = bitmap.hasAlpha ? 4 : 3
        let width = bitmap.width, height = bitmap.height, stride = width * channels
        var raw = [UInt8](repeating: 0, count: stride * height)
        bitmap.pixels.withUnsafeBufferPointer { p in
            var o = 0
            for i in Swift.stride(from: 0, to: p.count, by: 4) {
                raw[o] = p[i]; raw[o + 1] = p[i + 1]; raw[o + 2] = p[i + 2]
                if channels == 4 { raw[o + 3] = p[i + 3] }
                o += channels
            }
        }

        var header = withUnsafeBytes(of: UInt32(width).bigEndian, Array.init)
        header += withUnsafeBytes(of: UInt32(height).bigEndian, Array.init)
        header += [8, channels == 4 ? 6 : 2, 0, 0, 0]
        var out = PNGFile.signature + PNGFile.chunk("IHDR", header)
        if let profile = bitmap.iccProfile {
            out += PNGFile.chunk("iCCP", Array("ICC Profile".utf8) + [0, 0] + deflate(profile))
        }
        out += PNGFile.chunk("IDAT", deflate(filterRows(raw, stride: stride, bpp: channels), filtered: true))
        out += PNGFile.chunk("IEND", [])
        return out
    }

    /// Each row with the filter whose output has the smallest sum of
    /// absolute (signed) bytes: libpng's heuristic.
    static func filterRows(_ raw: [UInt8], stride: Int, bpp: Int) -> [UInt8] {
        let height = raw.count / stride
        var output = [UInt8](repeating: 0, count: (stride + 1) * height)
        var candidates = [[UInt8]](repeating: [UInt8](repeating: 0, count: stride), count: 5)
        raw.withUnsafeBufferPointer { raw in
            for y in 0..<height {
                let row = y * stride, prior = row - stride
                var sum0 = 0, sum1 = 0, sum2 = 0, sum3 = 0, sum4 = 0
                for i in 0..<stride {
                    let x = Int(raw[row + i])
                    let a = i >= bpp ? Int(raw[row + i - bpp]) : 0
                    let b = y > 0 ? Int(raw[prior + i]) : 0
                    let c = y > 0 && i >= bpp ? Int(raw[prior + i - bpp]) : 0
                    let p = a + b - c, pa = abs(p - a), pb = abs(p - b), pc = abs(p - c)
                    let paeth = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c)
                    let v0 = UInt8(x), v1 = UInt8(truncatingIfNeeded: x - a), v2 = UInt8(truncatingIfNeeded: x - b)
                    let v3 = UInt8(truncatingIfNeeded: x - (a + b) / 2), v4 = UInt8(truncatingIfNeeded: x - paeth)
                    candidates[0][i] = v0; candidates[1][i] = v1; candidates[2][i] = v2
                    candidates[3][i] = v3; candidates[4][i] = v4
                    sum0 += cost(v0); sum1 += cost(v1); sum2 += cost(v2); sum3 += cost(v3); sum4 += cost(v4)
                }
                let sums = [sum0, sum1, sum2, sum3, sum4]
                let best = sums.indices.min { sums[$0] < sums[$1] }!
                output[y * (stride + 1)] = UInt8(best)
                output.replaceSubrange((y * (stride + 1) + 1)..<((y + 1) * (stride + 1)), with: candidates[best])
            }
        }
        return output
    }

    @inline(__always) private static func cost(_ v: UInt8) -> Int { v < 128 ? Int(v) : 256 - Int(v) }
}
