// Minifies the site's own CSS and JS in Build/, after Ignite has written it.
//
// The sources under Assets/ stay readable and commented; only the deployed
// copies are squeezed. site.css alone goes from ~18 KB to ~6 KB compressed,
// and it's the stylesheet that blocks the first paint on every page.
//
// Both the plain files and their content-hashed copies (site.css and
// site.3f2a9c1e.css) are minified in place. The hash was taken from the
// readable source, which is fine: it only has to change when the content
// does, and minifying the same source always gives the same output.
//
// Vendored third-party files are left exactly as downloaded (see `vendored`),
// so a version bump stays a straight re-download and they're never touched by hand.
//
// Run by Scripts/build.sh after `swift run IgniteStarter`:  Scripts/site minify

import Foundation
import Minifier

public enum AssetMinifier {
    /// Name prefixes of vendored files: lightbox3 (bespoke build, kept
    /// verbatim), Embla (already minified) and lite-youtube-embed.
    static let vendored = ["lightbox3", "embla-carousel", "lite-yt-embed"]

    static func isVendored(_ url: URL) -> Bool {
        vendored.contains { url.lastPathComponent.hasPrefix($0) }
    }

    /// Minifies one file in place; returns its size before and after.
    static func minify(_ url: URL) throws -> (before: Int, after: Int) {
        let source = try Data(contentsOf: url)
        var out = url.pathExtension == "css" ? CSSMinifier.minify(source) : JavaScriptMinifier.minify(source)
        if out.last != 0x0A { out.append(0x0A) }
        try Data(out).write(to: url)
        return (source.count, out.count)
    }

    public static func run(build: URL = Repo.root.appendingPathComponent("Build")) throws -> Int32 {
        var before = 0, after = 0, count = 0
        for (folder, suffix) in [("css", "css"), ("js", "js")] {
            let directory = build.appendingPathComponent(folder)
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files.sorted(by: { $0.path < $1.path })
            where file.pathExtension == suffix && file.isFile && !isVendored(file) {
                let sizes = try minify(file)
                before += sizes.before
                after += sizes.after
                count += 1
            }
        }
        if count == 0 {
            printError("error: no CSS or JS found under \(build.path)")
            return 1
        }
        let format = NumberFormatter()
        format.numberStyle = .decimal
        format.locale = Locale(identifier: "en_US")
        print("Minified \(count) CSS/JS files: \(format.string(from: before as NSNumber)!) -> \(format.string(from: after as NSNumber)!) bytes")
        return 0
    }
}
