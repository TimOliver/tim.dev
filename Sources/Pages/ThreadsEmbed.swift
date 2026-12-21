// tim.dev - released into the public domain. No rights reserved.

import Foundation

/// Snapshot-backed cards. The share link and canonical URL both work offline.
/// A reply links to its parent without inserting it a second time.
enum ThreadsEmbed {
    private struct Photo: Decodable {
        let path, alt: String
        let width, height: Int
    }

    private struct Post: Decodable {
        let url, shareURL, user, displayName, avatar, caption, date: String
        let media: [Photo]
        let replyTo: String?
        let mentions: [String]?
    }

    private static let posts: [String: Post] = {
        let url = IgniteWebsite.packageRoot.appending(path: "threads-posts.json")
        do {
            return try JSONDecoder().decode([String: Post].self, from: Data(contentsOf: url))
        } catch {
            fatalError("Could not load threads-posts.json: \(error)")
        }
    }()

    static func card(for url: String, forFeed: Bool) -> String? {
        guard let (code, post) = posts.first(where: { $0.value.url == url || $0.value.shareURL == url }) else {
            return nil
        }
        let user = escape(post.user)
        var html = """
        <blockquote class="embed_social" data-platform="threads">
        <div class="header"><a class="name_header" href="https://www.threads.com/@\(user)">
        <img class="avatar" src="\(escape(post.avatar))" loading="lazy" sizes="46px" alt="" width="46" height="46">
        <div class="name"><span class="display_name">\(escape(post.displayName))</span><span class="account_name">@\(user)</span></div></a>
        <svg class="embed_logo" viewBox="0 0 976.98 1082" aria-hidden="true" width="30"><use href="/img/site/social-logos.svg#threads"></use></svg></div>
        """
        if let parent = post.replyTo.flatMap({ posts[$0] }) {
            html += #"<p class="reply-context">Replying to <a href="\#(escape(parent.url))">@\#(escape(parent.user))</a></p>"#
        }
        var caption = escape(post.caption).replacingOccurrences(of: "\n", with: "<br>")
        for handle in post.mentions ?? [] {
            let name = escape(handle)
            caption = caption.replacingOccurrences(of: "@\(name)", with: #"<a href="https://www.threads.com/@\#(name)">@\#(name)</a>"#)
        }
        html += #"<p class="text">\#(caption)</p>"#
        let carousel = !forFeed && post.media.count > 1
        if carousel {
            html += #"<div class="gallery" role="group" aria-label="Photos by @\#(user)"><div class="gallery-scroller"><div class="media gallery-track">"#
        } else if !post.media.isEmpty {
            html += #"<div class="media">"#
        }
        for photo in post.media {
            let path = escape(photo.path)
            let lightbox = forFeed ? "" : #" data-lightbox="threads-\#(escape(code))""#
            // The strip caps photos at 320px high. ArticleImages adds srcset on pages only.
            let width = Int(ceil(320 * Double(photo.width) / Double(photo.height)))
            let sizes = carousel ? "min(80vw, \(width)px)" : "min(100vw, 550px)"
            html += """
            <a href="\(path)"\(lightbox)><img draggable="false" src="\(path)" loading="lazy" sizes="\(sizes)" \
            width="\(photo.width)" height="\(photo.height)" alt="\(escape(photo.alt))" decoding="async"></a>
            """
        }
        if carousel {
            html += #"<span class="gallery-edge" aria-hidden="true"></span></div></div></div>"#
        } else if !post.media.isEmpty {
            html += "</div>"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "d MMMM yyyy"
        let date = ISO8601DateFormatter().date(from: post.date).map(formatter.string(from:)) ?? post.date
        html += #"<p class="meta"><a href="\#(escape(post.url))"><time datetime="\#(escape(post.date))">\#(escape(date))</time> · View on Threads ↗</a></p></blockquote>"#
        return html
    }
}
