// Checks generated routes, assets, metadata, article images and RSS content.
//
// Run by Scripts/build.sh after building:  Scripts/site check [Build]
// Only local references are checked; historical external sites are not fetched.

import Foundation
import SwiftSoup

/// What the checks need from one HTML document, gathered by a tokenizer
/// rather than a full HTML parser: a parser would silently repair the very
/// mistakes (nested anchors) being looked for.
struct Page {
    var ids: [String] = []
    var references: [(attribute: String, url: String)] = []
    var images: [[String: String]] = []
    var canonicals: [String] = []
    var ogURLs: [String] = []
    var robots: [String] = []
    var lang = ""
    var titles: [String] = []
    var descriptions: [String] = []
    /// Text outside pre/code/script/style.
    var text = ""
    var nestedAnchors = false

    init(_ html: String) {
        var codeDepth = 0, anchorDepth = 0, inTitle = false
        HTMLTokenizer.scan(html) { token in
            switch token {
            case .start(let tag, let attributes):
                // Later duplicates win, as with Python's dict(attrs).
                var attrs: [String: String] = [:]
                for (name, value) in attributes { attrs[name] = value }
                if ["pre", "code", "script", "style"].contains(tag) { codeDepth += 1 }
                if tag == "a" {
                    if anchorDepth > 0 { nestedAnchors = true }
                    anchorDepth += 1
                }
                if let id = attrs["id"], !id.isEmpty { ids.append(id) }
                if tag == "html" { lang = attrs["lang"] ?? "" }
                if tag == "title" {
                    inTitle = true
                    titles.append("")
                }
                if tag == "meta" && attrs["name"] == "description" { descriptions.append(attrs["content"] ?? "") }
                if tag == "link" && attrs["rel"] == "canonical" { canonicals.append(attrs["href"] ?? "") }
                if tag == "meta" && attrs["property"] == "og:url" { ogURLs.append(attrs["content"] ?? "") }
                if tag == "meta" && attrs["name"] == "robots" { robots.append(attrs["content"] ?? "") }
                if tag == "img" { images.append(attrs) }
                for key in ["href", "src"] {
                    if let value = attrs[key], !value.isEmpty { references.append((key, value)) }
                }
                for key in ["srcset", "data-srcset"] {
                    for candidate in (attrs[key] ?? "").split(separator: ",", omittingEmptySubsequences: false) {
                        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let url = trimmed.split(whereSeparator: { $0.isWhitespace }).first {
                            references.append((key, String(url)))
                        }
                    }
                }
            case .end(let tag):
                if tag == "title" { inTitle = false }
                if ["pre", "code", "script", "style"].contains(tag) { codeDepth = max(0, codeDepth - 1) }
                if tag == "a" { anchorDepth = max(0, anchorDepth - 1) }
            case .text(let text):
                if inTitle { titles[titles.count - 1] += text }
                if codeDepth == 0 { self.text += text }
            }
        }
    }
}

/// A minimal HTML tokenizer in the manner of Python's html.parser: start and
/// end tags (lowercased), attributes and text with character references
/// decoded, comments and doctypes skipped, script/style bodies as raw text.
enum HTMLTokenizer {
    enum Token {
        case start(String, [(String, String)])
        case end(String)
        case text(String)
    }

    static func scan(_ html: String, _ emit: (Token) -> Void) {
        let s = Array(html.utf8)
        var i = 0, textStart = 0
        func flushText(_ end: Int) {
            if end > textStart { emit(.text(decode(String(decoding: s[textStart..<end], as: UTF8.self)))) }
        }
        func isNameStart(_ c: UInt8) -> Bool { (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A }
        func find(_ needle: [UInt8], from start: Int, caseInsensitive: Bool = false) -> Int? {
            guard needle.count <= s.count else { return nil }
            var j = start
            while j + needle.count <= s.count {
                var hit = true
                for k in 0..<needle.count {
                    let a = s[j + k], b = needle[k]
                    if a != b && !(caseInsensitive && (a | 0x20) == (b | 0x20)) { hit = false; break }
                }
                if hit { return j }
                j += 1
            }
            return nil
        }

        while i < s.count {
            guard s[i] == 0x3C, i + 1 < s.count else { i += 1; continue }  // '<'
            let next = s[i + 1]
            if next == 0x21 {  // '<!': comment, doctype or CDATA
                flushText(i)
                if s[i...].starts(with: Array("<!--".utf8)) {
                    i = (find(Array("-->".utf8), from: i + 4) ?? s.count - 3) + 3
                } else {
                    i = (find([0x3E], from: i) ?? s.count - 1) + 1
                }
                textStart = i
                continue
            }
            if next == 0x2F, i + 2 < s.count, isNameStart(s[i + 2]) {  // '</name'
                flushText(i)
                var j = i + 2
                while j < s.count, s[j] != 0x3E, !isSpace(s[j]), s[j] != 0x2F { j += 1 }
                emit(.end(String(decoding: s[(i + 2)..<j], as: UTF8.self).lowercased()))
                i = (find([0x3E], from: j) ?? s.count - 1) + 1
                textStart = i
                continue
            }
            guard isNameStart(next) else { i += 1; continue }
            flushText(i)
            var j = i + 1
            while j < s.count, s[j] != 0x3E, !isSpace(s[j]), s[j] != 0x2F { j += 1 }
            let tag = String(decoding: s[(i + 1)..<j], as: UTF8.self).lowercased()
            var attributes: [(String, String)] = []
            // Attributes until '>' (quotes respected).
            while j < s.count {
                while j < s.count, isSpace(s[j]) || s[j] == 0x2F { j += 1 }
                guard j < s.count, s[j] != 0x3E else { break }
                let nameStart = j
                while j < s.count, !isSpace(s[j]), s[j] != 0x3E, s[j] != 0x3D, !(s[j] == 0x2F && j + 1 < s.count && s[j + 1] == 0x3E) { j += 1 }
                let name = String(decoding: s[nameStart..<j], as: UTF8.self).lowercased()
                while j < s.count, isSpace(s[j]) { j += 1 }
                var value = ""
                if j < s.count, s[j] == 0x3D {
                    j += 1
                    while j < s.count, isSpace(s[j]) { j += 1 }
                    if j < s.count, s[j] == 0x22 || s[j] == 0x27 {
                        let quote = s[j]
                        let end = s[(j + 1)...].firstIndex(of: quote) ?? s.count
                        value = String(decoding: s[(j + 1)..<end], as: UTF8.self)
                        j = min(s.count, end + 1)
                    } else {
                        let start = j
                        while j < s.count, !isSpace(s[j]), s[j] != 0x3E { j += 1 }
                        value = String(decoding: s[start..<j], as: UTF8.self)
                    }
                }
                if !name.isEmpty { attributes.append((name, decode(value))) }
            }
            i = min(s.count, j + 1)
            emit(.start(tag, attributes))
            if tag == "script" || tag == "style" {
                // Raw text up to the matching close tag.
                let close = find(Array("</\(tag)".utf8), from: i, caseInsensitive: true) ?? s.count
                if close > i { emit(.text(String(decoding: s[i..<close], as: UTF8.self))) }
                i = close
            }
            textStart = i
        }
        flushText(s.count)
    }

    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x09 || c == 0x0D || c == 0x0C }

    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return (try? Entities.unescape(text)) ?? text
    }
}

/// A parsed XML element (feeds and the sitemap).
final class XMLElement {
    let name: String
    var text = ""
    var children: [XMLElement] = []
    init(name: String) { self.name = name }

    /// The element's local name, without any namespace prefix.
    var localName: String { name.split(separator: ":").last.map(String.init) ?? name }

    func child(_ name: String) -> XMLElement? { children.first { $0.name == name } }

    var descendants: [XMLElement] { [self] + children.flatMap(\.descendants) }

    static func parse(_ data: Data) throws -> XMLElement {
        let delegate = Builder()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else {
            let error = parser.parserError.map { "\($0.localizedDescription)" } ?? "no root element"
            throw ToolError("invalid XML: \(error) (line \(parser.lineNumber))")
        }
        return root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLElement?
        var stack: [XMLElement] = []
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let element = XMLElement(name: name)
            stack.last?.children.append(element)
            if root == nil { root = element }
            stack.append(element)
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            stack.removeLast()
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
        func parser(_ parser: XMLParser, foundCDATA data: Data) { stack.last?.text += String(decoding: data, as: UTF8.self) }
    }
}

public struct SiteChecker {
    static let site = "https://tim.dev"
    let root: URL
    private(set) var errors: Set<String> = []

    init(root: URL) { self.root = root.standardizedFileURL.resolvingSymlinksInPath() }

    mutating func fail(_ file: URL, _ message: String) { errors.insert("\(file.relativePath(from: root)): \(message)") }

    func route(_ file: URL) -> String {
        let relative = file.relativePath(from: root)
        return "/" + (relative.hasSuffix("index.html") ? String(relative.dropLast(10)) : relative)
    }

    /// The local file (and fragment) a tim.dev URL points at, or nil for
    /// anything off-site or outside the build.
    func localTarget(_ url: String, base: String) -> (file: URL, fragment: String)? {
        guard let resolved = URL(string: url, relativeTo: URL(string: base))?.absoluteURL,
              ["http", "https"].contains(resolved.scheme ?? ""), resolved.host == "tim.dev", resolved.port == nil,
              resolved.user == nil
        else { return nil }
        let path = resolved.path(percentEncoded: true).removingPercentEncoding ?? resolved.path(percentEncoded: false)
        var target = root.appendingPathComponent(String(path.drop { $0 == "/" })).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard target.path == root.path || target.path.hasPrefix(prefix) else { return nil }
        if target.isDirectory { target = target.appendingPathComponent("index.html") }
        let fragment = resolved.fragment(percentEncoded: true).flatMap { $0.removingPercentEncoding } ?? ""
        return (target, fragment)
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    mutating func check() throws -> (pages: Int, feeds: Int) {
        let everything = allFiles(under: root, includingDirectories: true)
        let paths = everything.filter { $0.pathExtension == "html" && $0.isFile }
        if paths.isEmpty { throw ToolError("No HTML pages found in \(root.path); build the site first.") }
        var html: [String: String] = [:], pages: [String: Page] = [:]
        for path in paths {
            let text = try String(contentsOf: path, encoding: .utf8)
            html[path.path] = text
            pages[path.path] = Page(text)
        }

        for path in paths {
            let page = pages[path.path]!
            let base = Self.site + route(path)
            var counts: [String: Int] = [:]
            for id in page.ids { counts[id, default: 0] += 1 }
            let duplicates = page.ids.filter { counts[$0]! > 1 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            if !duplicates.isEmpty { fail(path, "duplicate IDs: [" + duplicates.map { "'\($0)'" }.joined(separator: ", ") + "]") }
            if page.nestedAnchors { fail(path, "nested anchors") }
            if path.path == root.appendingPathComponent("404.html").path {
                if !page.canonicals.isEmpty || !page.ogURLs.isEmpty || !page.robots.contains("noindex") {
                    fail(path, "error page must be noindex without a canonical/og:url")
                }
            } else if page.canonicals.count != 1 {
                fail(path, "expected one canonical, found \(page.canonicals.count)")
            } else {
                let canonical = page.canonicals[0]
                let parsed = URL(string: canonical)
                if parsed?.scheme != "https" || parsed?.host != "tim.dev" || (parsed?.path(percentEncoded: true) ?? "").contains("//") {
                    fail(path, "malformed canonical: \(canonical)")
                }
                if let target = localTarget(canonical, base: base), target.file.path != path.path {
                    fail(path, "canonical does not identify this output file: \(canonical)")
                }
                if page.ogURLs != [canonical] { fail(path, "og:url does not match canonical") }
            }
            for reference in page.references {
                guard let target = localTarget(reference.url, base: base) else { continue }
                if !target.file.isFile {
                    fail(path, "missing \(reference.attribute) target: \(reference.url)")
                } else if !target.fragment.isEmpty, let other = pages[target.file.path], !other.ids.contains(target.fragment) {
                    fail(path, "missing fragment: \(reference.url)")
                }
            }
            for img in page.images {
                let src = img["src"] ?? ""
                guard (URL(string: src)?.path(percentEncoded: true) ?? src).hasPrefix("/img/posts/") else { continue }
                let hasSize = ["width", "height"].allSatisfy { key in
                    let value = img[key] ?? ""
                    return !value.isEmpty && value.allSatisfy { $0.isASCII && $0.isNumber } && Int(value).map { $0 > 0 } == true
                }
                if !hasSize {
                    fail(path, "post image lacks intrinsic dimensions: \(src)")
                }
                if (img["srcset"] ?? "").isEmpty || (img["sizes"] ?? "").isEmpty {
                    fail(path, "post image lacks responsive candidates/sizes: \(src)")
                }
                if !["eager", "lazy"].contains(img["loading"] ?? "") { fail(path, "post image lacks loading policy: \(src)") }
            }
            if Self.matches(#"!?\[[^\]\n]+\]\((?:/|https?://)[^)]+\)|!\[\]\([^)]+\)"#, page.text) {
                fail(path, "unrendered Markdown link/image outside code")
            }
        }

        let feeds = everything.filter {
            $0.deletingLastPathComponent().standardizedFileURL.path == root.path
                && $0.lastPathComponent.hasPrefix("feed") && $0.pathExtension == "xml"
        }
        if feeds.count != 5 { errors.insert("Expected five RSS feeds, found \(feeds.count)") }
        for path in feeds {
            let feed: XMLElement
            do { feed = try XMLElement.parse(Data(contentsOf: path)) } catch {
                fail(path, "\(error)")
                continue
            }
            let items = feed.child("channel")?.children.filter { $0.name == "item" } ?? []
            if items.isEmpty { fail(path, "feed is empty") }
            for item in items {
                let link = item.child("link")?.text ?? ""
                if !Self.matches(#"^https://tim\.dev/\d{4}/"#, link) { fail(path, "non-blog item: \(link)") }
                if (URL(string: link)?.path(percentEncoded: true) ?? "").contains("//") { fail(path, "double slash in item URL: \(link)") }
                if item.child("guid")?.text != link { fail(path, "item guid/link mismatch: \(link)") }
                if !(localTarget(link, base: Self.site + "/")?.file.isFile ?? false) {
                    fail(path, "missing feed item destination: \(link)")
                }
                for element in item.children where ["description", "encoded"].contains(element.localName) {
                    let content = Page(element.text)
                    if Self.matches(#"!\[[^\]]*\]\("#, content.text) { fail(path, "unrendered Markdown image in \(link)") }
                    for reference in content.references {
                        if URL(string: reference.url)?.scheme == nil {
                            fail(path, "relative \(reference.attribute) in feed entry: \(reference.url)")
                        }
                        if let target = localTarget(reference.url, base: link), !target.file.isFile {
                            fail(path, "missing feed asset/link: \(reference.url)")
                        }
                    }
                }
            }
        }

        let cssURL = try NSRegularExpression(pattern: #"url\(\s*['"]?([^'")]+)['"]?\s*\)"#)
        for stylesheet in everything where stylesheet.pathExtension == "css" && stylesheet.isFile {
            let text = try String(contentsOf: stylesheet, encoding: .utf8)
            for match in cssURL.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let url = text[Range(match.range(at: 1), in: text)!].trimmingCharacters(in: .whitespacesAndNewlines)
                if let target = localTarget(url, base: Self.site + "/" + stylesheet.relativePath(from: root)), !target.file.isFile {
                    fail(stylesheet, "missing CSS asset: \(url)")
                }
            }
        }

        let sitemap = root.appendingPathComponent("sitemap.xml")
        do {
            for element in try XMLElement.parse(Data(contentsOf: sitemap)).descendants where element.localName == "loc" {
                let loc = element.text
                if !(localTarget(loc, base: Self.site + "/")?.file.isFile ?? false) {
                    fail(sitemap, "missing sitemap destination: \(loc)")
                } else if let path = URL(string: loc)?.path(percentEncoded: true), !(path.hasSuffix("/") || path.hasSuffix(".html")) {
                    fail(sitemap, "sitemap URL lacks the canonical trailing slash: \(loc)")
                }
            }
        } catch {
            errors.insert("sitemap.xml: \(error)")
        }

        // A page that uses a front-end feature must load its script;
        // Site.swift strips unused loaders from article pages and must never over-strip.
        let featureLoaders = [("data-lightbox", "/js/lightbox3.umd.js"), ("<lite-youtube", "/js/lite-yt-embed.js")]
        for path in paths {
            let text = html[path.path]!
            for (marker, script) in featureLoaders where text.contains(marker) {
                let dot = script.lastIndex(of: ".")!
                let stem = NSRegularExpression.escapedPattern(for: String(script[..<dot]))
                let ext = script[script.index(after: dot)...]
                if !Self.matches("src=\"\(stem)(\\.[0-9a-f]{8})?\\.\(ext)\"", text) {
                    fail(path, "uses \(marker) but does not load \(script)")
                }
            }
        }

        // Every page needs a language, one non-empty <title> and one
        // non-empty meta description (search results and link previews use them).
        for path in paths {
            let page = pages[path.path]!
            if page.lang.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { fail(path, "missing <html lang>") }
            if page.titles.count != 1 || page.titles[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fail(path, "needs exactly one non-empty <title>")
            }
            if page.descriptions.count != 1 || page.descriptions[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fail(path, "needs exactly one non-empty meta description")
            }
        }

        // Dotfiles (.DS_Store and the like) must never deploy; Site.swift
        // deletes them after publishing, so one here means that pass broke.
        for file in everything where file.lastPathComponent.hasPrefix(".") { fail(file, "dotfile in the build output") }

        return (paths.count, feeds.count)
    }

    public static func run(build: URL) throws -> Int32 {
        var checker = SiteChecker(root: build)
        let (pages, feeds) = try checker.check()
        for error in checker.errors.sorted() { printError(error) }
        print("Checked \(pages) HTML pages, \(feeds) RSS feeds and sitemap: \(checker.errors.count) error(s).")
        // Not an error: required collection Details rows nobody has filled in
        // yet. `swift run IgniteStarter` logs each one as "TBC: <path> <row>".
        let unfilled = allFiles(under: checker.root).filter {
            $0.pathExtension == "html" && ((try? String(contentsOf: $0, encoding: .utf8))?.contains("<dd>[TBC]</dd>") ?? false)
        }.count
        if unfilled > 0 { print("Note: \(unfilled) collection page(s) still show [TBC] Details rows.") }
        return checker.errors.isEmpty ? 0 : 1
    }
}
