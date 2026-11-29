// Composes the app hero images (Assets/img/apps/<slug>/hero.jpg).
//
// Each hero is 1600x1000: a background (gradient, glows, or Poke Ball
// imprints) with Tim's bezelled screenshots on top. It's composed in floating
// point and dithered once at the end, since 8-bit gradients band, then saved
// as JPEG quality 100 with 4:4:4 chroma (the lightbox target; `site media`
// derives the q95/q97 page variants from it).
//
// Sources are Tim's lossless bezel PNGs, never images pasted into chat (those
// arrive as lossy WebP). None are in the repo - several frames' licences
// forbid sharing the raw files - so they all live in
// ~/Desktop/App-PNGs/hero-frames/ (backed up separately), searched
// recursively: slkmeter-1/2.png (GadgetsGuy, CC BY 3.0), icomics-devices.webp
// (from icomics.net), micropoints-1/2.png, ipokedex-1/2.png (iPhone 4),
// pixiv-1/2.png (iPhone 5), Mercari-1/2/3.png (iPhone X), readingrace-1.png
// (iPad Air), osustream-bezel.png and osu-Pad.png (iPad Pro), and
// threads-1/2/3.png (Apple's own iPhone 16 Pro Max frame, likewise not to be
// shared) with threads-bg.jpg (Meta's Threads launch art; only a heavy blur
// of it ships), and luma-1/2/3.png (Apple's iPhone Air frame), and
// instagram-1/2/3.png (iPhone 14 Pro Max) and instagram-ipad.png (iPad Pro).
//
//     Scripts/site heroes [slug ...]               # all heroes, or just these
//     Scripts/site heroes --frames DIR [slug ...]  # sources from elsewhere
//
// Afterwards run `Scripts/site strip` on the heroes and `Scripts/site media`.

import CoreGraphics
import Foundation
import ImageIO

public enum AppHeroes {
    static let width = 1600, height = 1000
    static let all = ["micropoints", "ipokedex", "mercari-japan", "icomics", "pixiv", "slkmeter", "reading-race",
                      "osu-stream", "osu", "threads", "luma", "instagram", "instagram-for-ipad"]

    public static func run(slugs: [String], frames: URL, apps: URL = Repo.root.appendingPathComponent("Assets/img/apps")) throws {
        let composer = Composer(frames: frames, apps: apps)
        for slug in slugs.isEmpty ? all : slugs {
            guard let compose = recipes[slug] else { throw ToolError("unknown hero: \(slug) (known: \(all.joined(separator: ", ")))") }
            try composer.save(compose(composer), slug: slug)
        }
    }

    // MARK: Recipes

    static let recipes: [String: (Composer) throws -> Canvas] = [
        "micropoints": { c in
            var img = Canvas.radial(inner: (74, 190, 62), outer: (22, 92, 20), cy: 0.45, p: 1.3)
            var glow = Mask(width: width, height: height)
            for (x, y, r, a) in [(180, 180, 90, 40), (1420, 160, 70, 35), (1500, 820, 110, 30), (120, 860, 80, 30), (800, 940, 60, 25)] {
                glow.fillEllipse(x - r, y - r, x + r, y + r, value: Double(a) / 255)
            }
            img.over((150, 255, 140), glow.blurred(18))
            return try c.phonesOver(img, [c.load("micropoints-1.png"), c.load("micropoints-2.png")],
                                    height: 1086, tops: [18, 18], gap: 120, shadow: 0.45, sigma: 22, dy: 14, order: [0, 1])
        },
        "ipokedex": { c in
            var img = Canvas.radial(inner: (196, 28, 36), outer: (92, 8, 14), cy: 0.42, p: 1.2)
            let balls: [(Int, Int, Int, Double, Double)] = [
                (45, 300, 480, 15, 1.0), (40, 850, 440, -15, 0.75), (1560, 140, 460, -15, 0.9), (1555, 700, 520, 15, 1.0),
                (770, 45, 340, -15, 0.7), (820, 475, 300, -15, 0.8), (780, 905, 300, 15, 0.8),
            ]
            for (cx, cy, size, angle, k) in balls {
                // A padded canvas so the emboss shifts don't streak where a ball crosses the edge.
                let pad = 40
                let f = Mask.pokeBall(size: size, angle: angle, centre: (cx + pad, cy + pad),
                                      canvas: (width + 2 * pad, height + 2 * pad))
                func crop(_ m: Mask) -> Mask { m.cropped(x: pad, y: pad, width: width, height: height) }
                img.over((40, 0, 4), crop(f).scaled(0.30 * k))
                img.over((20, 0, 2), crop(f.minus(f.shifted(6, 6)).clipped().blurred(5)).scaled(0.75 * k))
                img.over((255, 140, 140), crop(f.minus(f.shifted(-3, -3)).clipped().blurred(2)).scaled(0.22 * k))
            }
            return try c.phonesOver(img, [c.load("ipokedex-2.png"), c.load("ipokedex-1.png")],
                                    height: 1086, tops: [18, 18], gap: 120, shadow: 0.5, sigma: 22, dy: 14, order: [0, 1])
        },
        "mercari-japan": { c in
            try c.phonesOver(Canvas(fill: 255), [c.load("Mercari-1.png"), c.load("Mercari-2.png"), c.load("Mercari-3.png")],
                             height: 944, tops: [28, 28, 28], gap: 50, shadow: 0.28, sigma: 26, dy: 18, order: [0, 2, 1])
        },
        "icomics": { c in
            // White, like Mercari, behind the iPad + iPhone render (both devices in one image).
            let device = try c.load("icomics-devices.webp")
            let h = pyRound(Double(device.height) * 1380 / Double(device.width))
            return try c.phonesOver(Canvas(fill: 255), [device], height: h, tops: [(height - h) / 2 + 10], gap: 0,
                                    shadow: 0.28, sigma: 26, dy: 18, order: [0])
        },
        "pixiv": { c in
            // pixiv blue (its marketing puts the bezels on blue): the icon's exact #0096FA at
            // the top, held through the upper half, then darkening toward the bottom, so the
            // card matches its icon. WWDC-style framing: the iPhone 5 screens (y 237-1373 in
            // the 1602px bezel PNGs) fill the height with 15px of phone above and below, so
            // the rounded ends never show.
            let s = 970.0 / 1136
            let top = pyRound(15 - 237 * s)
            return try c.phonesOver(Canvas.linear(top: (0, 150, 250), bottom: (0, 108, 200), p: 2.2),
                                    [c.load("pixiv-1.png"), c.load("pixiv-2.png")], height: pyRound(1602 * s),
                                    tops: [top, top], gap: 80, shadow: 0.45, sigma: 24, dy: 16, order: [0, 1])
        },
        "slkmeter": { c in
            // Flat black, like SLKMeter's own black UI, so the white bezels stand out (a lit
            // centre clashed with the gloss on the device renders). White Galaxy S II frames
            // (GadgetsGuy on DeviantArt, CC BY 3.0, credited on /acknowledgements/),
            // WWDC-style: the screens (y 151-1225 in the 1383px PNGs) fill the height with
            // 15px of phone above and below.
            let s = 970.0 / 1074
            let top = pyRound(15 - 151 * s)
            return try c.phonesOver(Canvas(fill: 0), [c.load("slkmeter-1.png"), c.load("slkmeter-2.png")],
                                    height: pyRound(1383 * s), tops: [top, top], gap: 70, shadow: 0.6, sigma: 24, dy: 16, order: [0, 1])
        },
        "reading-race": { c in
            // One white iPad Air in landscape with the landing screen already in it. Shown
            // whole (WWDC framing made a landscape iPad nearly full-bleed, which looked
            // awkward), centred on the game's own sky, a soft blue gradient. Multiply shadow
            // in a deep sky blue, so it reads as shade on the sky, not grey smudge.
            let h = 960
            return try c.phonesOver(Canvas.linear(top: (118, 196, 240), bottom: (186, 226, 248)), [c.load("readingrace-1.png")],
                                    height: h, tops: [(height - h) / 2], gap: 0, shadow: 0.55, sigma: 24, dy: 16, order: [0],
                                    tint: Canvas(fill: (40, 90, 150)))
        },
        "osu-stream": { c in
            // Gameplay in a Face ID 12.9" iPad Pro (the screenshots were taken on one; the
            // home indicator shows), composited by Tim from a Pixeden mockup. Pixeden forbids
            // sharing the raw file, so it lives outside the repo. Shown whole and centred on
            // a subtle deep purple, lit behind the iPad and falling to near-black at the
            // corners, picking up the gameplay's purple; tinted multiply shadow so it isn't muddy.
            let h = 960
            return try c.phonesOver(Canvas.radial(inner: (66, 24, 92), outer: (14, 5, 22), cy: 0.5, p: 1.1),
                                    [c.load("osustream-bezel.png")], height: h, tops: [(height - h) / 2], gap: 0,
                                    shadow: 0.6, sigma: 26, dy: 16, order: [0], tint: Canvas(fill: (70, 30, 100)))
        },
        "osu": { c in
            // osu! (lazer) gameplay in the same iPad Pro as osu!stream (Tim's composite of a
            // Pixeden frame, outside the repo). Same framing so the two pair up, on a subtle
            // deep osu! pink instead of purple, with a tinted multiply shadow.
            let h = 960
            return try c.phonesOver(Canvas.radial(inner: (92, 22, 60), outer: (20, 4, 13), cy: 0.5, p: 1.1),
                                    [c.load("osu-Pad.png")], height: h, tops: [(height - h) / 2], gap: 0,
                                    shadow: 0.6, sigma: 26, dy: 16, order: [0], tint: Canvas(fill: (100, 30, 70)))
        },
        "threads": { c in
            // Three iPhone 16 Pro Max screens (feed, profile, launch invite) in Apple's own
            // frame, width-bound like Mercari: phones 950px tall, ~50px apart, the middle one
            // on top. Behind them, Meta's Threads launch art (the ribbon of THREADS lettering)
            // cover-scaled, blurred until it's texture and darkened, so the orange-to-purple
            // ribbon glows through the gaps.
            var art = try c.load("threads-bg.jpg")
            art.hasAlpha = false
            art.fillAlpha()
            let square = art.resized(width: width, height: width)
            var img = Canvas(bitmap: square, cropTop: (width - height) / 2, rows: height).blurred(28)
            img.scale(0.4)
            let h = pyRound(950 * 3000 / 2956)  // the PNGs are 3000 tall with 22px of transparent margin
            return try c.phonesOver(img, (1...3).map { try c.load("threads-\($0).png") }, height: h,
                                    tops: Array(repeating: (height - h) / 2, count: 3), gap: 36,
                                    shadow: 0.6, sigma: 26, dy: 18, order: [0, 2, 1])
        },
        "luma": { c in
            // Three iPhone Air screens in Apple's frame, on white like Mercari: phones 950px
            // tall (the PNGs are 2880 tall with 26px of transparent margin), ~50px apart, middle on top.
            let h = pyRound(950 * 2880 / 2828)
            return try c.phonesOver(Canvas(fill: 255), (1...3).map { try c.load("luma-\($0).png") }, height: h,
                                    tops: Array(repeating: (height - h) / 2, count: 3), gap: 46,
                                    shadow: 0.28, sigma: 26, dy: 18, order: [0, 2, 1])
        },
        "instagram": { c in
            // Three iPhone 14 Pro Max screens (feed, profile, map), laid out like Threads, over
            // the dimmed Instagram gradient so the dark screens lead. Multiply shadow in a deep
            // shade of the gradient under it, so it isn't a grey smudge.
            let h = pyRound(950 * 2936 / 2910)  // the PNGs are 2936 tall with 13px of transparent margin
            return try c.phonesOver(Canvas.instagram(0.38), (1...3).map { try c.load("instagram-\($0).png") }, height: h,
                                    tops: Array(repeating: (height - h) / 2, count: 3), gap: 40,
                                    shadow: 0.6, sigma: 26, dy: 18, order: [0, 2, 1], tint: Canvas.instagram(0.35))
        },
        "instagram-for-ipad": { c in
            // The iPad app's home feed in a landscape iPad Pro (Tim's composite), shown whole
            // and centred like osu!, on the same dimmed Instagram gradient as the iPhone hero.
            let h = 960
            return try c.phonesOver(Canvas.instagram(0.38), [c.load("instagram-ipad.png")], height: h,
                                    tops: [(height - h) / 2], gap: 0, shadow: 0.6, sigma: 26, dy: 16, order: [0],
                                    tint: Canvas.instagram(0.35))
        },
    ]

    /// Python's round(): halves go to the even neighbour.
    static func pyRound(_ value: Double) -> Int { Int(value.rounded(.toNearestOrEven)) }

    // MARK: Composing

    struct Composer {
        let frames: URL
        let apps: URL

        /// A source found anywhere under the frames folder (Tim keeps per-app folders).
        func load(_ name: String) throws -> Bitmap {
            let hits = frames.isDirectory ? allFiles(under: frames).filter { $0.lastPathComponent == name } : []
            guard let file = hits.first else { throw ToolError("\(name) not found under \(frames.path)") }
            var bitmap = try ImageDecoding.decode(Data(contentsOf: file))
            bitmap.hasAlpha = true  // composited by its alpha, like Pillow's convert('RGBA')
            return bitmap
        }

        /// Draws each device in `order`, with a soft drop shadow beneath it.
        /// The shadow is plain black at alpha `shadow`, or with `tint`, a
        /// multiply by that colour (which darkens a coloured background
        /// without greying it out).
        func phonesOver(_ background: Canvas, _ phones: [Bitmap], height h: Int, tops: [Int], gap: Int, shadow: Double,
                        sigma: Double, dy: Int, order: [Int], tint: Canvas? = nil) throws -> Canvas {
            let W = AppHeroes.width, H = AppHeroes.height
            var img = background
            let scaled = phones.map { $0.resized(width: pyRound(Double($0.width) * Double(h) / Double($0.height)), height: h) }
            let total = scaled.reduce(0) { $0 + $1.width } + gap * (scaled.count - 1)
            var x = Int((Double(W - total) / 2).rounded(.down)), positions: [Int] = []
            for s in scaled {
                positions.append(x)
                x += s.width + gap
            }
            for i in order {
                let s = scaled[i], px = positions[i], py = tops[i]
                var alpha = Mask(width: W, height: H)
                var colour = Canvas(fill: 0)
                for y in stride(from: max(py, 0), to: min(py + s.height, H), by: 1) {
                    for x in stride(from: max(px, 0), to: min(px + s.width, W), by: 1) {
                        let from = ((y - py) * s.width + (x - px)) * 4, to = y * W + x
                        alpha.values[to] = Double(s.pixels[from + 3]) / 255
                        colour.values[to * 3] = Double(s.pixels[from])
                        colour.values[to * 3 + 1] = Double(s.pixels[from + 1])
                        colour.values[to * 3 + 2] = Double(s.pixels[from + 2])
                    }
                }
                let shade = alpha.shifted(0, dy).blurred(sigma).scaled(shadow).clipped()
                if let tint {
                    img.multiply(by: tint, amount: shade)
                } else {
                    img.over((0, 0, 0), shade)
                }
                img.over(colour, alpha)
            }
            return img
        }

        /// Dithers (triangular, +-1 level, seeded per app so reruns are
        /// identical), then saves JPEG q100 4:4:4.
        func save(_ img: Canvas, slug: String) throws {
            var rng = SplitMix64(seed: UInt64(slug.unicodeScalars.reduce(0) { $0 + Int($1.value) }))
            var pixels = [UInt8](repeating: 255, count: img.width * img.height * 4)
            for i in 0..<(img.width * img.height) {
                for c in 0..<3 {
                    let v = img.values[i * 3 + c] + rng.unit() - rng.unit()
                    pixels[i * 4 + c] = UInt8(max(0, min(255, v.rounded(.toNearestOrEven))))
                }
            }
            let bitmap = Bitmap(width: img.width, height: img.height, pixels: pixels, hasAlpha: false)
            let url = apps.appendingPathComponent("\(slug)/hero.jpg")
            try writeAtomically(Data(JPEGEncoder.encode(bitmap, quality: 100, chroma: .full)), to: url)
            print("wrote \(url.path)")
        }
    }
}

/// A small deterministic generator for the dither.
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }
}

/// A single-channel float image (alpha masks and shadows), 0...1.
struct Mask {
    let width: Int, height: Int
    var values: [Double]

    init(width: Int, height: Int, values: [Double]? = nil) {
        self.width = width
        self.height = height
        self.values = values ?? [Double](repeating: 0, count: width * height)
    }

    /// Fills an ellipse with Pillow's inclusive bounding box, unantialiased.
    mutating func fillEllipse(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, value: Double) {
        let cx = Double(x0 + x1) / 2, cy = Double(y0 + y1) / 2
        let rx = Double(x1 - x0 + 1) / 2, ry = Double(y1 - y0 + 1) / 2
        for y in stride(from: max(0, y0), through: min(height - 1, y1), by: 1) {
            for x in stride(from: max(0, x0), through: min(width - 1, x1), by: 1) {
                let dx = (Double(x) - cx) / rx, dy = (Double(y) - cy) / ry
                if dx * dx + dy * dy <= 1 { values[y * width + x] = value }
            }
        }
    }

    /// The Poke Ball outline (circle, band, ring, button) `size` across,
    /// rotated by `angle` degrees counter-clockwise, centred on `centre` in a
    /// canvas of `canvas` size. Drawn antialiased, standing in for Pillow's
    /// bicubic rotation of an aliased mask.
    static func pokeBall(size s: Int, angle: Double, centre: (Int, Int), canvas: (Int, Int)) -> Mask {
        let (w, h) = canvas
        var bytes = [UInt8](repeating: 0, count: w * h)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            // Top-left origin like Pillow, then rotate about the ball's centre.
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: CGFloat(centre.0), y: CGFloat(centre.1))
            context.rotate(by: -angle * .pi / 180)
            context.translateBy(x: -CGFloat(s) / 2, y: -CGFloat(s) / 2)
            let size = CGFloat(s)
            func ellipse(_ r: CGFloat, _ grey: CGFloat) {
                context.setFillColor(gray: grey, alpha: 1)
                context.fillEllipse(in: CGRect(x: size / 2 - r, y: size / 2 - r, width: 2 * r, height: 2 * r))
            }
            ellipse(size / 2, 1)
            let band = CGFloat(Int(Double(s) * 0.085))
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: CGFloat(s / 2) - band / 2, width: size, height: band))
            ellipse(CGFloat(Int(Double(s) * 0.21)), 0)
            ellipse(CGFloat(Int(Double(s) * 0.13)), 1)
        }
        return Mask(width: w, height: h, values: bytes.map { Double($0) / 255 })
    }

    func cropped(x: Int, y: Int, width w: Int, height h: Int) -> Mask {
        var out = Mask(width: w, height: h)
        for row in 0..<h { for col in 0..<w { out.values[row * w + col] = values[(row + y) * width + col + x] } }
        return out
    }

    /// Moved by (dx, dy); what's uncovered is 0.
    func shifted(_ dx: Int, _ dy: Int) -> Mask {
        var out = Mask(width: width, height: height)
        for y in stride(from: max(dy, 0), to: min(height, height + dy), by: 1) {
            for x in stride(from: max(dx, 0), to: min(width, width + dx), by: 1) { out.values[y * width + x] = values[(y - dy) * width + x - dx] }
        }
        return out
    }

    func minus(_ other: Mask) -> Mask { Mask(width: width, height: height, values: zip(values, other.values).map(-)) }
    func scaled(_ k: Double) -> Mask { Mask(width: width, height: height, values: values.map { $0 * k }) }
    func clipped() -> Mask { Mask(width: width, height: height, values: values.map { min(1, max(0, $0)) }) }

    /// Three box passes per axis, approximating a Gaussian of `sigma`.
    func blurred(_ sigma: Double) -> Mask {
        Mask(width: width, height: height, values: boxBlur(values, width: width, height: height, channels: 1, sigma: sigma))
    }
}

/// An RGB float image, 0...255 per channel.
struct Canvas {
    let width: Int, height: Int
    var values: [Double]

    init(fill: Double) {
        width = AppHeroes.width
        height = AppHeroes.height
        values = [Double](repeating: fill, count: width * height * 3)
    }

    init(fill colour: (Double, Double, Double)) {
        self.init(fill: 0)
        for i in 0..<(width * height) {
            values[i * 3] = colour.0; values[i * 3 + 1] = colour.1; values[i * 3 + 2] = colour.2
        }
    }

    init(width: Int, height: Int, values: [Double]) {
        self.width = width
        self.height = height
        self.values = values
    }

    /// `rows` rows of an opaque bitmap, from `cropTop`.
    init(bitmap: Bitmap, cropTop: Int, rows: Int) {
        width = bitmap.width
        height = rows
        values = [Double](repeating: 0, count: width * rows * 3)
        for y in 0..<rows {
            for x in 0..<width {
                let from = ((y + cropTop) * width + x) * 4, to = (y * width + x) * 3
                for c in 0..<3 { values[to + c] = Double(bitmap.pixels[from + c]) }
            }
        }
    }

    /// From `inner` at (W/2, H*cy) out to `outer` at the corners' distance.
    static func radial(inner: (Double, Double, Double), outer: (Double, Double, Double), cy: Double, p: Double) -> Canvas {
        var canvas = Canvas(fill: 0)
        let W = Double(canvas.width), H = Double(canvas.height), R = hypot(W / 2, H / 2)
        for y in 0..<canvas.height {
            for x in 0..<canvas.width {
                let t = pow(min(1, hypot(Double(x) - W / 2, Double(y) - H * cy) / R), p)
                let i = (y * canvas.width + x) * 3
                canvas.values[i] = inner.0 * (1 - t) + outer.0 * t
                canvas.values[i + 1] = inner.1 * (1 - t) + outer.1 * t
                canvas.values[i + 2] = inner.2 * (1 - t) + outer.2 * t
            }
        }
        return canvas
    }

    /// A vertical gradient; p > 1 holds the top colour longer.
    static func linear(top: (Double, Double, Double), bottom: (Double, Double, Double), p: Double = 1) -> Canvas {
        var canvas = Canvas(fill: 0)
        for y in 0..<canvas.height {
            let t = pow(Double(y) / Double(canvas.height - 1), p)
            let colour = [top.0 * (1 - t) + bottom.0 * t, top.1 * (1 - t) + bottom.1 * t, top.2 * (1 - t) + bottom.2 * t]
            for x in 0..<canvas.width { for c in 0..<3 { canvas.values[(y * canvas.width + x) * 3 + c] = colour[c] } }
        }
        return canvas
    }

    /// Instagram's own brand gradient, drawn here (no source art): yellow at
    /// the bottom left through orange, pink and purple to blue at the top
    /// right, dimmed by k.
    static func instagram(_ k: Double) -> Canvas {
        let stops: [(Double, [Double])] = [(0, [254, 218, 117]), (0.25, [250, 126, 30]), (0.5, [214, 41, 118]),
                                           (0.75, [150, 47, 191]), (1, [79, 91, 213])]
        var canvas = Canvas(fill: 0)
        let W = Double(canvas.width), H = Double(canvas.height)
        for y in 0..<canvas.height {
            for x in 0..<canvas.width {
                let d = min(1, max(0, hypot((Double(x) - 0.15 * W) / W, (Double(y) - 1.15 * H) / W) / 1.35))
                let upper = stops.firstIndex { $0.0 >= d } ?? stops.count - 1
                let lower = max(0, upper - 1)
                let span = stops[upper].0 - stops[lower].0
                let t = span > 0 ? (d - stops[lower].0) / span : 0
                for c in 0..<3 {
                    canvas.values[(y * canvas.width + x) * 3 + c] =
                        (stops[lower].1[c] * (1 - t) + stops[upper].1[c] * t) * k
                }
            }
        }
        return canvas
    }

    mutating func scale(_ k: Double) { for i in values.indices { values[i] *= k } }

    /// Paints `colour` over the image with per-pixel `alpha`.
    mutating func over(_ colour: (Double, Double, Double), _ alpha: Mask) {
        for i in 0..<(width * height) {
            let a = min(1, max(0, alpha.values[i]))
            values[i * 3] = values[i * 3] * (1 - a) + colour.0 * a
            values[i * 3 + 1] = values[i * 3 + 1] * (1 - a) + colour.1 * a
            values[i * 3 + 2] = values[i * 3 + 2] * (1 - a) + colour.2 * a
        }
    }

    mutating func over(_ colour: Canvas, _ alpha: Mask) {
        for i in 0..<(width * height) {
            let a = min(1, max(0, alpha.values[i]))
            for c in 0..<3 { values[i * 3 + c] = values[i * 3 + c] * (1 - a) + colour.values[i * 3 + c] * a }
        }
    }

    /// A multiply blend by `tint` (0...255 per channel), weighted by `amount`.
    mutating func multiply(by tint: Canvas, amount: Mask) {
        for i in 0..<(width * height) {
            let a = amount.values[i]
            for c in 0..<3 {
                let v = values[i * 3 + c]
                values[i * 3 + c] = v * (1 - a) + v * tint.values[i * 3 + c] / 255 * a
            }
        }
    }

    func blurred(_ sigma: Double) -> Canvas {
        Canvas(width: width, height: height, values: boxBlur(values, width: width, height: height, channels: 3, sigma: sigma))
    }
}

/// Three box passes per axis (edge pixels repeated), approximating a
/// Gaussian of `sigma`.
func boxBlur(_ input: [Double], width: Int, height: Int, channels: Int, sigma: Double) -> [Double] {
    let r = max(1, Int(((sqrt(12 * sigma * sigma / 3 + 1) - 1) / 2).rounded(.toNearestOrEven)))
    var a = input
    var out = [Double](repeating: 0, count: a.count)
    let n = Double(2 * r + 1)
    for horizontal in [false, true] {
        let length = horizontal ? width : height, lines = horizontal ? height : width
        for _ in 0..<3 {
            for line in 0..<lines {
                for c in 0..<channels {
                    func index(_ i: Int) -> Int {
                        let k = min(length - 1, max(0, i))
                        return (horizontal ? line * width + k : k * width + line) * channels + c
                    }
                    var sum = 0.0
                    for i in -r...r { sum += a[index(i)] }
                    for i in 0..<length {
                        out[index(i)] = sum / n
                        sum += a[index(i + r + 1)] - a[index(i - r)]
                    }
                }
            }
            swap(&a, &out)
        }
    }
    return a
}
