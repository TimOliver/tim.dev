// Removes private metadata (EXIF and its GPS, XMP, IPTC, comments, embedded
// thumbnails) from the images under Assets/img/.
//
// Losslessly, by dropping segments and chunks: the pixels are never touched,
// so an image loses nothing however often it's stripped. What stays is what
// draws the image: the JFIF header, the ICC profile, Adobe's colour-transform
// marker, and for PNGs transparency, colour and animation chunks.
//
// The exception is an EXIF orientation other than upright, which can only be
// kept by applying it to the pixels: those images are rotated and re-encoded
// (a JPEG with its own quantization tables, chroma sampling and
// progressiveness). GIFs are left alone (no standard private metadata).
//
// Run by the pre-commit hook on staged images, and by hand:
//     Scripts/site strip              # every original under Assets/img/
//     Scripts/site strip <path>...

import Foundation

public enum MetadataStripper {
    /// Generated <stem>@<width>w variants: rebuilt from their originals, so
    /// the full sweep skips them.
    static let variantPattern = try! NSRegularExpression(pattern: #"@\d+w\.[^.]+$"#)

    static func isVariant(_ name: String) -> Bool {
        variantPattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// Strips one file in place; true if it was rewritten.
    @discardableResult
    public static func strip(_ url: URL) throws -> Bool {
        let suffix = url.pathExtension.lowercased()
        guard ["jpg", "jpeg", "png"].contains(suffix) else { return false }
        let data = try Data(contentsOf: url)
        guard let clean = try stripped(data) else { return false }
        try writeAtomically(Data(clean), to: url, copyingModeOf: url)
        return true
    }

    /// The image without its metadata, or nil if it has none.
    static func stripped(_ data: Data) throws -> [UInt8]? {
        let bytes = [UInt8](data)
        if bytes.starts(with: PNGFile.signature) { return try strippedPNG(bytes, data) }
        if bytes.starts(with: [0xFF, 0xD8]) { return try strippedJPEG(bytes, data) }
        throw ToolError("cannot identify image file")
    }

    // MARK: JPEG

    private static func keeps(_ segment: JPEGFile.Segment) -> Bool {
        switch segment.marker {
        case 0xE0:
            // JFIF, unless it carries a thumbnail (bytes 12-13: its size).
            let p = Array(segment.payload)
            return segment.payloadStarts(with: "JFIF\0") && p.count >= 14 && p[12] == 0 && p[13] == 0
        case 0xE2: return segment.payloadStarts(with: "ICC_PROFILE\0")
        case 0xEE: return segment.payloadStarts(with: "Adobe")
        case 0xE1...0xEF, 0xFE: return false  // other APPn (EXIF, XMP, IPTC, ...) and comments
        default: return true
        }
    }

    private static func strippedJPEG(_ bytes: [UInt8], _ data: Data) throws -> [UInt8]? {
        let file = try JPEGFile(bytes)
        let orientation = try ImageDecoding.info(data).orientation
        let dirty = file.segments.contains { !keeps($0) } || !file.trailing.isEmpty
        guard dirty || orientation != 1 else { return nil }
        if (2...8).contains(orientation) {
            // Rotate the pixels, then re-encode as the source was encoded.
            let bitmap = try ImageDecoding.decode(data).oriented(orientation)
            let tables = file.quantizationTables, components = file.components
            guard let luma = components.first.flatMap({ tables[$0.table] }) else { throw ToolError("JPEG has no quantization table") }
            let chroma = components.dropFirst().first.flatMap { tables[$0.table] } ?? luma
            return try JPEGEncoder.encode(bitmap, quality: 0, chroma: file.isFullChroma ? .full : .subsampled,
                                          progressive: file.isProgressive, tables: (luma, chroma))
        }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        for piece in file.pieces {
            switch piece {
            case .segment(let segment) where keeps(segment): out += segment.bytes
            case .segment: break
            case .scanData(let scan): out += scan
            }
        }
        return out
    }

    // MARK: PNG

    /// Everything a PNG needs to be drawn as intended; any other chunk
    /// (text, XMP, EXIF, timestamps, vendor data such as C2PA) goes.
    private static let pngChunks: Set<String> = [
        "IHDR", "PLTE", "IDAT", "IEND", "tRNS", "iCCP", "sRGB", "gAMA", "cHRM", "cICP",
        "sBIT", "pHYs", "bKGD", "acTL", "fcTL", "fdAT",
    ]

    private static func strippedPNG(_ bytes: [UInt8], _ data: Data) throws -> [UInt8]? {
        let file = try PNGFile(bytes)
        let orientation = try ImageDecoding.info(data).orientation
        let dirty = file.chunks.contains { !pngChunks.contains($0.type) }
        guard dirty || orientation != 1 else { return nil }
        if (2...8).contains(orientation) {
            if file.isAnimated { throw ToolError("an animated PNG with an EXIF orientation needs an animation-aware editor") }
            return PNGEncoder.encode(try ImageDecoding.decode(data).oriented(orientation))
        }
        return PNGFile.signature + file.chunks.filter { pngChunks.contains($0.type) }.flatMap(\.bytes)
    }

    // MARK: Command

    /// `paths` empty: sweep Assets/img/ (originals only), quietly when nothing
    /// needed stripping. Returns the exit status.
    public static func run(paths: [String], images: URL = Repo.root.appendingPathComponent("Assets/img")) -> Int32 {
        let files: [URL], base: URL?
        if paths.isEmpty {
            guard images.isDirectory else {
                printError("error: \(images.path) not found")
                return 1
            }
            files = allFiles(under: images).filter { !isVariant($0.lastPathComponent) }
            base = images
        } else {
            files = paths.map { URL(fileURLWithPath: $0) }
            base = nil
        }
        var stripped: [String] = [], errors = 0
        for file in files {
            let display = base.map { file.relativePath(from: $0) } ?? file.path
            do {
                if try strip(file) { stripped.append(display) }
            } catch {
                errors += 1
                printError("  error processing \(display): \(error)")
            }
        }
        if base != nil && stripped.isEmpty { return errors > 0 ? 1 : 0 }
        print("scanned: \(files.count) files")
        print("stripped: \(stripped.count)")
        for path in stripped { print("  \(path)") }
        return errors > 0 ? 1 : 0
    }
}
