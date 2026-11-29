// Generates responsive variants + LQIP blur placeholders for post and
// collection media, and writes media-manifest.json at the repo root.
//
// Sources are the images dropped into Assets/img/{posts,apps,code,art,talks,about}/.
// For each source this emits <stem>@<width>w<ext> variants beside it,
// computes a ~20px-wide base64 blur placeholder, and records the intrinsic
// dimensions (so cards reserve space and never shift as images load).
//
// The manifest is a BUILD INPUT, not site output - it lives at the repo root
// rather than under Assets/, because everything under Assets/ is copied
// verbatim into Build/ and shipped.
//
// Idempotent: re-runs reuse a variant while its source's bytes (and this
// pipeline's code) are unchanged, recorded in .media-cache.json (gitignored;
// CI caches it with the variants). Content, not mtimes: a fresh checkout
// reuses everything, and a replacement with an older date is still rebuilt.
// Generated variants are never themselves treated as sources.
//
// GIFs and animated PNGs retain their original animation and receive
// metadata without resized variants. Original source files are never modified.
//
// Run by Scripts/build.sh, or after adding or changing images:  Scripts/site media

import Foundation

public struct MediaPipeline {
    static let collections = ["posts", "apps", "code", "art", "talks", "about"]
    static let variantWidths = [400, 800, 1200, 1600]
    static let lqipWidth = 20
    static let sourceSuffixes: Set<String> = ["png", "jpg", "jpeg", "gif"]

    let root: URL
    var assets: URL { root.appendingPathComponent("Assets") }
    var manifestURL: URL { root.appendingPathComponent("media-manifest.json") }
    /// Which source bytes each variant was made from (variant path ->
    /// fingerprint). Lives with the variants, not in the committed manifest:
    /// a CI cache restored from an older run must never pair new fingerprints
    /// with old variant files.
    var cacheURL: URL { root.appendingPathComponent(".media-cache.json") }

    /// Called with each width actually encoded (tests count re-encodes).
    var onEncode: ((Int) -> Void)?

    public init(root: URL = Repo.root) { self.root = root }

    /// The code that decides a variant's bytes: editing any of it rebuilds
    /// every variant.
    static let codeHash: String = {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = ["MediaPipeline.swift", "Bitmap.swift", "Encoders.swift", "ImageFiles.swift"]
        var data = Data()
        for name in files {
            guard let contents = try? Data(contentsOf: directory.appendingPathComponent(name)) else {
                fatalError("media: can't read \(name) to fingerprint the pipeline")
            }
            data += contents
        }
        return sha256Hex(data)
    }()

    // MARK: Names

    private static let variantSuffix = try! NSRegularExpression(pattern: #"@\d+w$"#)

    /// True for files this pipeline generated (<stem>@<width>w<ext>) - NOT
    /// any "@" in the stem; validateSource() makes that a loud failure.
    static func isVariant(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        return variantSuffix.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) != nil
    }

    /// srcset is a comma-and-whitespace-delimited list, so a space or comma in
    /// a filename splits mid-URL and the browser silently falls back to the
    /// 20px blur. "@" is reserved for this pipeline's own variant suffix (a
    /// hand-made icon@2x.png would otherwise be skipped as a variant).
    func validateSource(_ url: URL) throws {
        let name = url.relativePath(from: assets)
        if name.contains(where: { $0.isWhitespace }) || name.contains(",") || name.contains("@") {
            throw ToolError("""
                error: \(url.relativePath(from: root)) has a space, comma, or '@' in its filename. \
                Rename it (spaces/commas break srcset parsing; '@' is reserved for this pipeline's own \
                <stem>@<width>w variants) and re-run Scripts/site media.
                """)
        }
    }

    /// Assets/img/apps/x/icon.png -> /img/apps/x/icon.png
    func sitePath(_ url: URL) -> String { "/" + url.relativePath(from: assets) }

    private func sibling(_ src: URL, width: Int, ext: String) -> URL {
        src.deletingLastPathComponent()
            .appendingPathComponent("\(src.deletingPathExtension().lastPathComponent)@\(width)w.\(ext)")
    }

    // MARK: Pipeline

    /// Source bytes plus the pipeline's code: either changing means new variants.
    func fingerprint(_ data: Data) -> String {
        String(sha256Hex(data + Data(Self.codeHash.utf8)).prefix(24))
    }

    func lqip(_ image: Bitmap) -> String {
        let height = max(1, Int((Double(image.height) * Double(Self.lqipWidth) / Double(image.width)).rounded()))
        let tiny = image.resized(width: Self.lqipWidth, height: height)
        return "data:image/png;base64," + Data(PNGEncoder.encode(tiny)).base64EncodedString()
    }

    struct Context {
        var stamps: [String: String]
        var newStamps: [String: String] = [:]
        var expected: Set<String> = []
    }

    /// Emits downscaled variants (never upscaled); returns [(width, site path)].
    func buildVariants(_ src: URL, data: Data, image: Bitmap, animated: Bool, context: inout Context) throws -> [(Int, String)] {
        // GIFs and animated PNGs keep their frames: an original-only srcset.
        if src.pathExtension.lowercased() == "gif" || animated { return [(image.width, sitePath(src))] }

        // Screenshots with baked-in device chrome are transparent PNGs - keep
        // PNG (a JPEG would fill the bezel's transparency black). An OPAQUE
        // PNG (a photo saved as PNG) may encode far smaller as JPEG; each
        // width uses whichever is smaller by a clear margin.
        let isPNG = src.pathExtension.lowercased() == "png"
        let hasAlpha = isPNG && image.hasAlpha
        let jpegOK = !hasAlpha && !(isPNG && src.deletingPathExtension().appendingPathExtension("jpg").isFile)
        let stamp = fingerprint(data)
        let originalSize = data.count
        var out: [(Int, String)] = []

        // Downscaled widths, plus a re-encode at the source's own width: some
        // originals (high-quality renders, PNG photos) are several times
        // heavier per pixel than a quality-80 JPEG, and the largest candidate
        // is what 2x/3x screens fetch. The untouched original stays the
        // lightbox target.
        let widths = Self.variantWidths.filter { Double($0) < Double(image.width) * 0.9 } + [image.width]
        for width in widths {
            // A rejected variant is deleted, so remember the verdict for these
            // exact source bytes rather than re-encoding it on every run.
            let verdict = "keep-original:\(sitePath(src))@\(width)w"
            if context.stamps[verdict] == stamp {
                context.newStamps[verdict] = stamp
                continue
            }
            let variant = try encodeVariant(src, image: image, width: width, isPNG: isPNG, hasAlpha: hasAlpha,
                                            jpegOK: jpegOK, stamp: stamp, context: context)
            context.newStamps[sitePath(variant)] = stamp
            // Keep a variant only when it beats the original by enough to
            // matter (antialiasing a tiny flat PNG can even make it bigger).
            let size = variant.fileSize
            let worthwhile = width == image.width
                ? Double(size) <= Double(originalSize) * 0.8 && originalSize - size >= 10_000
                : size < originalSize
            if !worthwhile {
                context.newStamps[verdict] = stamp
                continue
            }
            context.expected.insert(variant.path)
            out.append((width, sitePath(variant)))
        }
        // The source is the largest candidate unless a full-width re-encode won.
        if out.last?.0 != image.width { out.append((image.width, sitePath(src))) }
        return out
    }

    /// Writes (or reuses) <stem>@<width>w as PNG or JPEG; returns its path.
    func encodeVariant(_ src: URL, image: Bitmap, width: Int, isPNG: Bool, hasAlpha: Bool, jpegOK: Bool,
                       stamp: String, context: Context) throws -> URL {
        let sourceExt = src.pathExtension.lowercased()
        let asPNG = isPNG ? sibling(src, width: width, ext: "png") : nil
        let asJPEG = jpegOK
            ? sibling(src, width: width, ext: ["jpg", "jpeg"].contains(sourceExt) ? src.pathExtension : "jpg") : nil
        // Reuse whichever format a previous run chose from these same bytes.
        for existing in [asPNG, asJPEG].compactMap({ $0 }) where existing.isFile && context.stamps[sitePath(existing)] == stamp {
            return existing
        }
        onEncode?(width)

        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        var resized = image.resized(width: width, height: height)
        resized.hasAlpha = hasAlpha
        if !hasAlpha { resized.fillAlpha() }

        var png: [UInt8]?, jpeg: [UInt8]?
        if asPNG != nil { png = PNGEncoder.encode(resized) }
        if asJPEG != nil {
            // Converted PNGs are often screenshots with text: a little more
            // quality. A 4:4:4 JPEG source (the app heroes, where 4:2:0 smears
            // red UI text) is a showcase graphic, not a photo: it keeps 4:4:4
            // at q95, q97 for the full-width copy (q80 flattens dithered
            // gradients into blocks).
            let fullChroma = ["jpg", "jpeg"].contains(sourceExt) && (try? JPEGFile([UInt8](Data(contentsOf: src))).isFullChroma) == true
            if fullChroma {
                jpeg = try JPEGEncoder.encode(resized, quality: width == image.width ? 97 : 95, chroma: .full)
            } else {
                jpeg = try JPEGEncoder.encode(resized, quality: isPNG ? 85 : 80, chroma: .subsampled)
            }
        }
        // PNG wins unless JPEG is clearly smaller.
        let chosen: (URL, [UInt8])
        if let png, let jpeg {
            chosen = Double(jpeg.count) > Double(png.count) * 0.75 ? (asPNG!, png) : (asJPEG!, jpeg)
        } else {
            chosen = png.map { (asPNG!, $0) } ?? (asJPEG!, jpeg!)
        }
        for other in [asPNG, asJPEG].compactMap({ $0 }) where other != chosen.0 {
            try? FileManager.default.removeItem(at: other)
        }
        try writeAtomically(Data(chosen.1), to: chosen.0)
        return chosen.0
    }

    /// Deletes generated variants no current source+width still asks for (a
    /// replaced or renamed source otherwise leaves dead bytes that deploy).
    func pruneOrphanedVariants(_ expected: Set<String>) throws {
        for collection in Self.collections {
            let directory = assets.appendingPathComponent("img/\(collection)")
            guard directory.isDirectory else { continue }
            for file in allFiles(under: directory) where Self.isVariant(file) && !expected.contains(file.path) {
                try FileManager.default.removeItem(at: file)
                print("pruned orphaned variant: \(file.relativePath(from: assets))")
            }
        }
    }

    /// One source's manifest entry, and the variants and verdicts it recorded.
    func process(_ src: URL, stamps: [String: String]) throws -> (entry: JSON, context: Context) {
        let data = try Data(contentsOf: src)
        let info: ImageInfo, decoded: Bitmap
        do {
            info = try ImageDecoding.info(data)
            decoded = try ImageDecoding.decode(data)
        } catch {
            throw ToolError("\(src.relativePath(from: root)): \(error)")
        }
        // Match how a browser displays an EXIF-oriented original, without
        // modifying it (stripping is a separate step).
        let animated = info.frameCount > 1
        let image = animated ? decoded : decoded.oriented(info.orientation)
        var context = Context(stamps: stamps)
        let variants = try buildVariants(src, data: data, image: image, animated: animated, context: &context)
        let entry = JSON.object([
            "width": .int(image.width),
            "height": .int(image.height),
            "lqip": .string(lqip(image)),
            "srcset": .string(variants.map { "\($0.1) \($0.0)w" }.joined(separator: ", ")),
        ])
        return (entry, context)
    }

    public func run() throws {
        var stamps: [String: String] = [:]
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            stamps = cached
        }
        var sources: [URL] = []
        for collection in Self.collections {
            let directory = assets.appendingPathComponent("img/\(collection)")
            guard directory.isDirectory else { continue }
            for src in allFiles(under: directory)
            where Self.sourceSuffixes.contains(src.pathExtension.lowercased()) && !Self.isVariant(src)
                && !src.lastPathComponent.hasPrefix(".") {
                try validateSource(src)
                sources.append(src)
            }
        }

        // Sources are independent (each writes only its own variants), so
        // they're processed across every core; a cold run is mostly encoding.
        var results = [Result<(entry: JSON, context: Context), Error>?](repeating: nil, count: sources.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: sources.count) { index in
            let result = Result { try process(sources[index], stamps: stamps) }
            lock.lock()
            results[index] = result
            lock.unlock()
        }

        var context = Context(stamps: stamps)
        var manifest: [String: JSON] = [:]
        for (src, result) in zip(sources, results) {
            let (entry, own) = try result!.get()
            manifest[sitePath(src)] = entry
            context.newStamps.merge(own.newStamps) { $1 }
            context.expected.formUnion(own.expected)
        }

        try pruneOrphanedVariants(context.expected)
        let kept = context.newStamps.filter { key, _ in
            key.hasPrefix("keep-original:") || assets.appendingPathComponent(String(key.dropFirst())).isFile
        }
        try writeAtomically(JSON.object(kept.mapValues { .string($0) }).pretty, to: cacheURL)
        try writeAtomically(JSON.object(manifest).pretty, to: manifestURL)
        print("media-manifest.json: \(manifest.count) image(s)")
    }
}
