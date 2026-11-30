// Decoded pixels for the media tools: 8-bit RGBA with straight (not
// premultiplied) alpha, plus the colour profile they're in.
//
// PNGs decode through swift-png, which gives their exact stored values (a
// CoreGraphics redraw can nudge them by a level, and that noise costs a
// lossless re-encode dearly). JPEGs decode through swift-jpeg: ImageIO hands
// large baseline JPEGs to Apple silicon's hardware decoder, which rounds
// differently from its software path, so a Mac and a CI runner made
// different variants from the same file. GIFs (and any JPEG swift-jpeg can't
// read, such as CMYK) decode through ImageIO.

import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import JPEG
import PNG

struct Bitmap {
    var width: Int
    var height: Int
    /// width * height * 4 bytes, RGBA, straight alpha.
    var pixels: [UInt8]
    /// True when the source format can be transparent (an alpha channel or a
    /// tRNS key), whatever its pixels hold - the same test Pillow's mode gave.
    var hasAlpha: Bool
    /// The source's RGB ICC profile, carried into every encode; nil means sRGB.
    var iccProfile: [UInt8]?

    init(width: Int, height: Int, pixels: [UInt8], hasAlpha: Bool, iccProfile: [UInt8]? = nil) {
        precondition(pixels.count == width * height * 4)
        self.width = width
        self.height = height
        self.pixels = pixels
        self.hasAlpha = hasAlpha
        self.iccProfile = iccProfile
    }
}

/// What ImageIO reports about a file without decoding it.
struct ImageInfo {
    let width: Int
    let height: Int
    let frameCount: Int
    /// EXIF/TIFF orientation, 1 (upright) when absent.
    let orientation: Int
}

enum ImageDecoding {
    static func info(_ data: Data) throws -> ImageInfo {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw ToolError("cannot identify image file") }
        return ImageInfo(width: width, height: height, frameCount: CGImageSourceGetCount(source),
                         orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1)
    }

    /// The first frame as stored (orientation not applied).
    static func decode(_ data: Data) throws -> Bitmap {
        let bytes = [UInt8](data)
        if bytes.starts(with: PNGFile.signature) { return try decodePNG(bytes) }
        if bytes.starts(with: [0xFF, 0xD8]), let bitmap = try decodeJPEG(bytes) { return bitmap }
        return try decodeWithImageIO(data)
    }

    static func decodeWithImageIO(_ data: Data) throws -> Bitmap {
        let bytes = [UInt8](data)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw ToolError("cannot identify image file") }
        var profile: [UInt8]?
        if bytes.starts(with: [0xFF, 0xD8]) { profile = try JPEGFile(bytes).iccProfile }
        return render(image, profile: rgbProfile(profile))
    }

    private static func decodePNG(_ bytes: [UInt8]) throws -> Bitmap {
        var stream = ByteSource(bytes)
        let image: PNG.Image
        do { image = try PNG.Image.decompress(stream: &stream) } catch { throw ToolError("corrupt PNG: \(error)") }
        let rgba = image.unpack(as: PNG.RGBA<UInt8>.self)
        var pixels = [UInt8](repeating: 0, count: rgba.count * 4)
        for (i, p) in rgba.enumerated() {
            pixels[i * 4] = p.r; pixels[i * 4 + 1] = p.g; pixels[i * 4 + 2] = p.b; pixels[i * 4 + 3] = p.a
        }
        // Pillow's test: an alpha channel (colour type 4 or 6) or a tRNS chunk.
        let file = try PNGFile(bytes)
        let colorType = file.chunks[0].data.dropFirst(9).first ?? 0
        let hasAlpha = colorType == 4 || colorType == 6 || file.chunks.contains { $0.type == "tRNS" }
        return Bitmap(width: image.size.x, height: image.size.y, pixels: pixels, hasAlpha: hasAlpha,
                      iccProfile: rgbProfile(image.metadata.colorProfile?.profile))
    }

    /// A YCbCr or greyscale JPEG, or nil for anything else. swift-jpeg does
    /// the entropy decode and IDCT; chroma upsampling and the conversion to
    /// RGB are done here. Its own upsampler is generic code that runs
    /// unspecialised from another module (~6 s for a 4 MP photo, against
    /// ~30 ms here), and its RGB conversion truncates rather than rounds,
    /// darkening everything by half a level on average.
    private static func decodeJPEG(_ bytes: [UInt8]) throws -> Bitmap? {
        var stream = JPEGByteSource(bytes)
        guard let spectral = try? JPEG.Data.Spectral<JPEG.Common>.decompress(stream: &stream) else { return nil }
        switch spectral.layout.format {
        case .ycc8, .y8: break
        default: return nil  // an unusual component layout: let ImageIO interpret it
        }
        let planar = spectral.idct()
        let width = planar.size.x, height = planar.size.y
        let channels = (0..<planar.count).map { upsample(planar[$0], to: planar.size, scale: planar.layout.scale) }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        @inline(__always) func byte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, v.rounded()))) }
        if channels.count == 1 {
            for i in 0..<width * height {
                let y = UInt8(clamping: channels[0][i])
                pixels[i * 4] = y; pixels[i * 4 + 1] = y; pixels[i * 4 + 2] = y
            }
        } else {
            let (luma, blue, red) = (channels[0], channels[1], channels[2])
            for i in 0..<width * height {
                let y = Float(luma[i]), cb = Float(blue[i]) - 128, cr = Float(red[i]) - 128
                pixels[i * 4] = byte(y + 1.402 * cr)
                pixels[i * 4 + 1] = byte(y - 0.344136 * cb - 0.714136 * cr)
                pixels[i * 4 + 2] = byte(y + 1.772 * cb)
            }
        }
        return Bitmap(width: width, height: height, pixels: pixels, hasAlpha: false,
                      iccProfile: rgbProfile(try JPEGFile(bytes).iccProfile))
    }

    /// One plane at full image size. A subsampled plane is filled in
    /// bilinearly with its samples centred on the pixels they cover (as
    /// libjpeg's default "fancy" upsampling does), the same arithmetic as
    /// swift-jpeg's `interleaved()`.
    private static func upsample(_ plane: JPEG.Data.Planar<JPEG.Common>.Plane, to size: (x: Int, y: Int),
                                 scale: (x: Int, y: Int)) -> [UInt16] {
        let (planeWidth, planeHeight) = plane.size
        var samples = [UInt16](repeating: 0, count: planeWidth * planeHeight)
        for y in 0..<planeHeight { for x in 0..<planeWidth { samples[y * planeWidth + x] = plane[x: x, y: y] } }
        let (width, height) = size
        if plane.factor == scale {
            var out = [UInt16](repeating: 0, count: width * height)
            for y in 0..<height { for x in 0..<width { out[y * width + x] = samples[y * planeWidth + x] } }
            return out
        }
        // For each output column (and row): the two source samples and the weight of the second.
        func taps(_ count: Int, factor: Int, scale: Int, last: Int) -> [(Int, Int, Float)] {
            (0..<count).map { o in
                let (i, f) = (factor - scale + 2 * factor * o).quotientAndRemainder(dividingBy: 2 * scale)
                return (i, min(i + 1, last), max(0, min(Float(f) / Float(2 * scale), 1)))
            }
        }
        let columns = taps(width, factor: plane.factor.x, scale: scale.x, last: planeWidth - 1)
        let rows = taps(height, factor: plane.factor.y, scale: scale.y, last: planeHeight - 1)
        var out = [UInt16](repeating: 0, count: width * height)
        samples.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                for (y, (top, bottom, ty)) in rows.enumerated() {
                    let r0 = top * planeWidth, r1 = bottom * planeWidth
                    for (x, (left, right, tx)) in columns.enumerated() {
                        let upper = Float(s[r0 + left]) * (1 - tx) + Float(s[r0 + right]) * tx
                        let lower = Float(s[r1 + left]) * (1 - tx) + Float(s[r1 + right]) * tx
                        o[y * width + x] = UInt16((upper * (1 - ty) + lower * ty).rounded())
                    }
                }
            }
        }
        return out
    }

    /// Draws a CGImage into straight-alpha RGBA. An RGB image keeps its own
    /// colour space (so no conversion happens); anything else (CMYK, grey,
    /// indexed) is converted to sRGB.
    static func render(_ image: CGImage, profile: [UInt8]?) -> Bitmap {
        let width = image.width, height = image.height
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let space: CGColorSpace
        var keptProfile = profile
        if let own = image.colorSpace, own.model == .rgb {
            space = own
        } else {
            space = CGColorSpace(name: CGColorSpace.sRGB)!
            keptProfile = nil
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space,
                bitmapInfo: (hasAlpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var bitmap = Bitmap(width: width, height: height, pixels: pixels, hasAlpha: hasAlpha, iccProfile: keptProfile)
        if hasAlpha { bitmap.unpremultiply() } else { bitmap.fillAlpha() }
        return bitmap
    }

    /// Only an RGB profile describes the RGB pixels the tools write.
    static func rgbProfile(_ profile: [UInt8]?) -> [UInt8]? {
        guard let profile, profile.count > 20, Array(profile[16..<20]) == Array("RGB ".utf8) else { return nil }
        return profile
    }
}

/// An in-memory source for swift-png.
struct ByteSource: PNG.BytestreamSource {
    let bytes: [UInt8]
    var position = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    mutating func read(count: Int) -> [UInt8]? {
        guard position + count <= bytes.count else { return nil }
        defer { position += count }
        return Array(bytes[position..<position + count])
    }
}

/// An in-memory source for swift-jpeg.
struct JPEGByteSource: JPEG.Bytestream.Source {
    let bytes: [UInt8]
    var position = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    mutating func read(count: Int) -> [UInt8]? {
        guard position + count <= bytes.count else { return nil }
        defer { position += count }
        return Array(bytes[position..<position + count])
    }
}

extension Bitmap {
    /// True when some pixel isn't fully opaque.
    var usesAlpha: Bool { stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] != 255 } }

    mutating func fillAlpha() {
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
    }

    mutating func unpremultiply() {
        pixels.withUnsafeMutableBytes { buffer in
            var image = vImage_Buffer(data: buffer.baseAddress, height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: width * 4)
            vImageUnpremultiplyData_RGBA8888(&image, &image, vImage_Flags(kvImageNoFlags))
        }
    }

    mutating func premultiply() {
        pixels.withUnsafeMutableBytes { buffer in
            var image = vImage_Buffer(data: buffer.baseAddress, height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: width * 4)
            vImagePremultiplyData_RGBA8888(&image, &image, vImage_Flags(kvImageNoFlags))
        }
    }

    /// Lanczos-3 downscaling (and upscaling): a separable windowed-sinc
    /// filter whose window widens with the downscale factor, so every source
    /// pixel contributes. Both passes run in floating point and round once at
    /// the end; edges repeat the border pixel. vImage's high-quality scaler,
    /// used at first, came out softer: ~0.4 ssimulacra2 lower (about one JPEG
    /// quality step) on the site's variants. Transparent images are filtered
    /// premultiplied, so the colour under clear pixels can't bleed out.
    func resized(width newWidth: Int, height newHeight: Int) -> Bitmap {
        if newWidth == width && newHeight == height { return self }
        var plane = [Float](repeating: 0, count: pixels.count)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = hasAlpha ? Float(pixels[i + 3]) / 255 : 1
            plane[i] = Float(pixels[i]) * alpha
            plane[i + 1] = Float(pixels[i + 1]) * alpha
            plane[i + 2] = Float(pixels[i + 2]) * alpha
            plane[i + 3] = Float(pixels[i + 3])
        }
        // Rows first, then columns; `step` and `next` are the float offsets
        // along a line and between lines, in and out.
        let wide = Resampler.filter(plane, lines: height, length: width, to: newWidth,
                                    step: 4, next: width * 4, outStep: 4, outNext: newWidth * 4)
        let done = Resampler.filter(wide, lines: newWidth, length: height, to: newHeight,
                                    step: newWidth * 4, next: 4, outStep: newWidth * 4, outNext: 4)
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        func byte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, v.rounded()))) }
        for i in stride(from: 0, to: out.count, by: 4) {
            let a = byte(done[i + 3])
            let scale: Float = hasAlpha ? (a == 0 ? 0 : 255 / Float(a)) : 1
            out[i] = byte(done[i] * scale)
            out[i + 1] = byte(done[i + 1] * scale)
            out[i + 2] = byte(done[i + 2] * scale)
            out[i + 3] = hasAlpha ? a : 255
        }
        return Bitmap(width: newWidth, height: newHeight, pixels: out, hasAlpha: hasAlpha, iccProfile: iccProfile)
    }

    /// The image as it's meant to be displayed, given its EXIF orientation
    /// (1-8; 1 is upright).
    func oriented(_ orientation: Int) -> Bitmap {
        guard (2...8).contains(orientation) else { return self }
        let swaps = orientation >= 5
        let outWidth = swaps ? height : width, outHeight = swaps ? width : height
        var output = [UInt8](repeating: 0, count: pixels.count)
        for y in 0..<outHeight {
            for x in 0..<outWidth {
                // The source pixel shown at (x, y).
                let (sx, sy): (Int, Int)
                switch orientation {
                case 2: (sx, sy) = (width - 1 - x, y)
                case 3: (sx, sy) = (width - 1 - x, height - 1 - y)
                case 4: (sx, sy) = (x, height - 1 - y)
                case 5: (sx, sy) = (y, x)
                case 6: (sx, sy) = (y, height - 1 - x)
                case 7: (sx, sy) = (width - 1 - y, height - 1 - x)
                default: (sx, sy) = (width - 1 - y, x)  // 8
                }
                let from = (sy * width + sx) * 4, to = (y * outWidth + x) * 4
                output[to] = pixels[from]; output[to + 1] = pixels[from + 1]
                output[to + 2] = pixels[from + 2]; output[to + 3] = pixels[from + 3]
            }
        }
        return Bitmap(width: outWidth, height: outHeight, pixels: output, hasAlpha: hasAlpha, iccProfile: iccProfile)
    }
}

/// The 1-D half of `Bitmap.resized`.
enum Resampler {
    static let lobes: Float = 3

    static func lanczos(_ x: Float) -> Float {
        if x == 0 { return 1 }
        if abs(x) >= lobes { return 0 }
        let px = Float.pi * x
        return lobes * sin(px) * sin(px / lobes) / (px * px)
    }

    /// Resamples `lines` lines of RGBA floats, each `length` pixels long, to
    /// `newLength`. The strides (in floats) let one routine run along rows or
    /// down columns.
    static func filter(_ input: [Float], lines: Int, length: Int, to newLength: Int,
                       step: Int, next: Int, outStep: Int, outNext: Int) -> [Float] {
        if newLength == length { return input }
        let ratio = Float(length) / Float(newLength)
        let spread = max(ratio, 1)  // stretch the kernel when shrinking
        let radius = lobes * spread
        // Taps per output pixel: source index and normalised weight.
        var taps: [[(Int, Float)]] = []
        taps.reserveCapacity(newLength)
        for o in 0..<newLength {
            let centre = (Float(o) + 0.5) * ratio - 0.5
            let first = Int((centre - radius).rounded(.up)), last = Int((centre + radius).rounded(.down))
            var row: [(Int, Float)] = []
            var sum: Float = 0
            for s in first...last {
                let weight = lanczos((Float(s) - centre) / spread)
                if weight == 0 { continue }
                row.append((min(max(s, 0), length - 1), weight))
                sum += weight
            }
            taps.append(row.map { ($0.0, $0.1 / sum) })
        }
        var output = [Float](repeating: 0, count: lines * newLength * 4)
        input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                for r in 0..<lines {
                    for o in 0..<newLength {
                        var c0: Float = 0, c1: Float = 0, c2: Float = 0, c3: Float = 0
                        for (s, weight) in taps[o] {
                            let p = r * next + s * step
                            c0 += src[p] * weight; c1 += src[p + 1] * weight
                            c2 += src[p + 2] * weight; c3 += src[p + 3] * weight
                        }
                        let q = r * outNext + o * outStep
                        dst[q] = c0; dst[q + 1] = c1; dst[q + 2] = c2; dst[q + 3] = c3
                    }
                }
            }
        }
        return output
    }
}
