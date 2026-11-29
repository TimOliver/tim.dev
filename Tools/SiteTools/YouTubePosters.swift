// Fetches a local poster for every YouTube video embedded in a post.
//
// Posts embed YouTube as a raw iframe (WordPress era) or a <lite-youtube>;
// the build turns both into the click-to-play facade, whose placeholder would
// otherwise be fetched from YouTube's image server on page load. This saves
// each video's thumbnail once as Assets/img/posts/youtube/<id>.jpg
// (committed, like any post image), so nothing contacts YouTube until Play
// is pressed.
//
// Already-saved posters are never re-fetched, so a normal build makes no
// network requests. The largest thumbnail YouTube has is kept (maxres
// 1280x720, else sd, else hq). Metadata is stripped like every other image.
// Fails if any video still has no poster: the Swift build refuses to render
// one without.
//
//     Scripts/site posters

import Foundation

public enum YouTubePosters {
    // The same embeds ArticleContent rewrites: iframe src (any youtube host,
    // protocol-relative included) and an explicit <lite-youtube videoid>.
    static let iframe = try! NSRegularExpression(
        pattern: #"<iframe\b[^>]*\bsrc=["'](?:https?:)?//(?:www\.)?youtube(?:-nocookie)?\.com/embed/([A-Za-z0-9_-]{11})"#,
        options: .caseInsensitive)
    static let lite = try! NSRegularExpression(
        pattern: #"<lite-youtube\b[^>]*\bvideoid=["']([A-Za-z0-9_-]{11})["']"#, options: .caseInsensitive)
    static let sizes = ["maxresdefault", "sddefault", "hqdefault"]

    static func videoIDs(posts: URL) throws -> [String] {
        var ids = Set<String>()
        let files = try FileManager.default.contentsOfDirectory(at: posts, includingPropertiesForKeys: nil)
        for post in files where post.pathExtension == "md" {
            let text = try String(contentsOf: post, encoding: .utf8)
            for pattern in [iframe, lite] {
                for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    ids.insert(String(text[Range(match.range(at: 1), in: text)!]))
                }
            }
        }
        return ids.sorted()
    }

    /// The largest real thumbnail's bytes, or nil. YouTube answers a missing
    /// size with a 120x90 grey placeholder (sometimes as a 200), so check.
    static func fetch(_ id: String) -> Data? {
        for size in sizes {
            var request = URLRequest(url: URL(string: "https://i.ytimg.com/vi/\(id)/\(size).jpg")!, timeoutInterval: 20)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = HTTP.send(request), (200..<300).contains(response.statusCode),
                  let info = try? ImageDecoding.info(data) else { continue }
            if (info.width, info.height) != (120, 90) { return data }
        }
        return nil
    }

    public static func run(root: URL = Repo.root) throws {
        let out = root.appendingPathComponent("Assets/img/posts/youtube")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var missing: [String] = []
        for id in try videoIDs(posts: root.appendingPathComponent("Content/posts")) {
            let target = out.appendingPathComponent("\(id).jpg")
            if target.isFile { continue }
            guard let data = fetch(id) else {
                missing.append(id)
                continue
            }
            try data.write(to: target)
            print("youtube-posters: saved \(target.relativePath(from: root))")
            try MetadataStripper.strip(target)
        }
        if !missing.isEmpty {
            throw ToolError("youtube-posters: no thumbnail for \(missing.joined(separator: ", "))"
                + " - save one by hand as Assets/img/posts/youtube/<id>.jpg")
        }
    }
}

/// One synchronous request (the tools are command-line programs; blocking is fine).
enum HTTP {
    static func send(_ request: URLRequest) -> (Data, HTTPURLResponse)? {
        switch sendResult(request) {
        case .success(let result): return result
        case .failure: return nil
        }
    }

    static func sendResult(_ request: URLRequest) -> Result<(Data, HTTPURLResponse), Error> {
        let done = DispatchSemaphore(value: 0)
        var result: Result<(Data, HTTPURLResponse), Error> = .failure(ToolError("no response"))
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else if let response = response as? HTTPURLResponse {
                result = .success((data ?? Data(), response))
            }
            done.signal()
        }.resume()
        done.wait()
        return result
    }
}
