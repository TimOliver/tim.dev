// Syncs Build/ to a Bunny storage zone, uploading only what changed.
//
// The build is deterministic (two builds of the same commit are
// byte-identical), so a deploy is a diff: hash every file in Build/, compare
// with the SHA-256 checksums Bunny reports for the files it holds, then
//
//   1. upload new and changed files - everything else first, HTML and feeds
//      last, so no page goes live before the CSS, JS and images it points at;
//   2. delete files that are no longer in the build;
//   3. purge the URLs whose files changed or went away - after the delete, so
//      the CDN can't re-fetch a removed file in between (or the whole pull
//      zone, past `purgeAllOver` URLs).
//
// Purges are exact (Bunny treats a URL ending in "/" or containing "*" as a
// prefix purge, which is rate-limited to bursts of 20, so pages are purged
// with exactPath=true). Query-string variants such as /post/?fbclid=... rely
// on the pull zone's "Ignore query strings" setting, which caches them as one URL.
//
// Bunny's directory listing reports each file's SHA-256 as Checksum. As a
// fallback, every deploy also stores the full path -> checksum map as
// /.deploy-manifest.json, used for any file the listing leaves unhashed.
//
// Nothing is uploaded twice and nothing unchanged is purged, so a new post is
// a handful of requests.

import Foundation

public enum DeployCommand {
    public static let help = """
        Credentials come from the environment (GitHub Actions secrets):

          BUNNY_STORAGE_ZONE   storage zone name
          BUNNY_STORAGE_KEY    storage zone password (FTP & API access)
          BUNNY_STORAGE_HOST   region endpoint, e.g. syd.storage.bunnycdn.com
                               (default storage.bunnycdn.com, Falkenstein)
          BUNNY_API_KEY        account API key, for purging
          BUNNY_PULL_ZONE_ID   pull zone id, for a full purge
          SITE_URL             default https://tim.dev

        For testing, --against DIR treats a local folder as the storage zone.
        """

    public static func run(build: URL, against: URL?, dryRun: Bool, force: Bool) throws {
        let environment = ProcessInfo.processInfo.environment
        let site = (environment["SITE_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://tim.dev")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let zone: Zone
        if let against {
            zone = LocalZone(root: against)
        } else {
            let missing = ["BUNNY_STORAGE_ZONE", "BUNNY_STORAGE_KEY"].filter { (environment[$0] ?? "").isEmpty }
            if !missing.isEmpty { throw ToolError("deploy: missing " + missing.joined(separator: ", ")) }
            zone = BunnyZone(zone: environment["BUNNY_STORAGE_ZONE"]!, key: environment["BUNNY_STORAGE_KEY"]!,
                             host: environment["BUNNY_STORAGE_HOST"].flatMap { $0.isEmpty ? nil : $0 } ?? "storage.bunnycdn.com")
        }
        var deployer = Deployer(zone: zone, site: site)
        deployer.apiKey = environment["BUNNY_API_KEY"]
        deployer.pullZone = environment["BUNNY_PULL_ZONE_ID"].flatMap { $0.isEmpty ? nil : $0 }
        _ = try deployer.deploy(build: build, dryRun: dryRun, force: force)
    }
}

/// Where the site is stored: Bunny, or a local folder in tests and --against.
protocol Zone {
    /// Stored path -> uppercase SHA-256, "" where the zone didn't say.
    func checksums() throws -> [String: String]
    func put(_ path: String, _ data: Data, checksum: String) throws
    func delete(_ path: String) throws
    func read(_ path: String) throws -> Data?
    /// A local stand-in has no CDN in front of it to purge.
    var isLocal: Bool { get }
}

struct Deployer {
    static let workers = 12
    static let purgeAllOver = 300
    static let manifest = ".deploy-manifest.json"
    /// Pages and feeds go up after the files they reference.
    static let last = [".html", ".xml", ".txt", ".webmanifest"]

    let zone: Zone
    let site: String
    var apiKey: String?
    var pullZone: String?
    /// Sends one purge request instead of the Bunny API (tests).
    var purgeRequest: ((String) throws -> Void)?
    /// Called just before purging (tests check it follows the deletes).
    var willPurge: (() -> Void)?

    init(zone: Zone, site: String) {
        self.zone = zone
        self.site = site
    }

    /// Build-relative path -> SHA-256 (uppercase hex, as Bunny reports it).
    static func localFiles(_ build: URL) throws -> [String: String] {
        var files: [String: String] = [:]
        for file in allFiles(under: build) where !file.lastPathComponent.hasPrefix(".") {
            files[file.relativePath(from: build)] = sha256Hex(try Data(contentsOf: file), uppercase: true)
        }
        return files
    }

    /// The URLs a stored file answers to, for an exact purge: a page by its
    /// folder (/post/, how it's linked and requested) and its /index.html
    /// spelling; anything else by its own URL.
    static func urls(for path: String, site: String) -> [String] {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        allowed.insert(charactersIn: "/_.-~")
        let url = site + "/" + path.addingPercentEncoding(withAllowedCharacters: allowed)!
        if path == "index.html" || path.hasSuffix("/index.html") {
            return [String(url.dropLast("index.html".count)), url]
        }
        return [url]
    }

    static func plan(local: [String: String], remote: [String: String]) -> (changed: [String], removed: [String]) {
        let changed = local.filter { remote[$0.key] != $0.value }.keys.sorted {
            let a = isLast($0), b = isLast($1)
            return a != b ? !a : $0 < $1
        }
        return (changed, remote.keys.filter { local[$0] == nil }.sorted())
    }

    static func isLast(_ path: String) -> Bool { last.contains { path.hasSuffix($0) } }

    func deploy(build: URL, dryRun: Bool, force: Bool = false) throws -> (changed: [String], removed: [String]) {
        let local = try Self.localFiles(build)
        guard local["index.html"] != nil, local["404.html"] != nil else {
            throw ToolError("deploy: \(build.path) doesn't look like a finished build (no index.html/404.html)")
        }
        var remote = try zone.checksums()
        // Any file the listing didn't hash: trust the last deploy's manifest.
        if remote.values.contains(where: \.isEmpty) {
            let stored = (try? zone.read(Self.manifest)).flatMap { $0 }
            if let stored, let manifest = try? JSONSerialization.jsonObject(with: stored) as? [String: String] {
                for (path, digest) in remote where digest.isEmpty { remote[path] = manifest[path] ?? "" }
            }
        }
        let (changed, removed) = Self.plan(local: local, remote: remote)
        print("deploy: \(local.count) files in the build, \(remote.count) on the zone; "
              + "\(changed.count) to upload, \(removed.count) to delete")
        for path in changed { print((remote[path] == nil ? "new:     " : "changed: ") + path) }
        for path in removed { print("removed: " + path) }
        // A wrong --build or a half-empty Build/ would otherwise wipe the site.
        if removed.count > max(50, remote.count / 4) && !force && !dryRun {
            throw ToolError("deploy: refusing to delete \(removed.count) of \(remote.count) files; "
                            + "re-run with --force if that's intended")
        }
        if !dryRun {
            // Assets first, then pages: two passes keep that order under concurrency.
            for batch in [changed.filter { !Self.isLast($0) }, changed.filter(Self.isLast)] {
                try concurrently(batch) { path in
                    try zone.put(path, Data(contentsOf: build.appendingPathComponent(path)), checksum: local[path]!)
                }
            }
            // Delete before purging, or the CDN could re-cache a removed file
            // from storage in between.
            try concurrently(removed) { try zone.delete($0) }
            // What's on the zone now, for the next deploy's fallback.
            let data = try JSONSerialization.data(withJSONObject: local, options: [.sortedKeys])
            try zone.put(Self.manifest, data, checksum: sha256Hex(data, uppercase: true))
        }
        // New files have nothing cached; only replaced and removed ones need a purge.
        var stale = Set<String>()
        for path in changed where remote[path] != nil { stale.formUnion(Self.urls(for: path, site: site)) }
        for path in removed { stale.formUnion(Self.urls(for: path, site: site)) }
        willPurge?()
        try purge(stale.sorted(), dryRun: dryRun || zone.isLocal)
        return (changed, removed)
    }

    func purge(_ urls: [String], dryRun: Bool) throws {
        guard !urls.isEmpty else { return }
        if urls.count > Self.purgeAllOver, let pullZone {
            print("purge: whole pull zone (\(urls.count) URLs changed)")
            if !dryRun { try api("https://api.bunny.net/pullzone/\(pullZone)/purgeCache") }
            return
        }
        for url in urls { print("purge: \(url)") }
        guard !dryRun else { return }
        // exactPath: a URL ending in "/" is otherwise a prefix purge (for the
        // home page, the whole site), which Bunny rate-limits far harder.
        try concurrently(urls) { url in
            var query = URLComponents(string: "https://api.bunny.net/purge")!
            query.queryItems = [URLQueryItem(name: "url", value: url), URLQueryItem(name: "exactPath", value: "true")]
            // URLComponents leaves "/" and ":" alone in a query; Bunny wants the value fully encoded.
            query.percentEncodedQuery = query.percentEncodedQuery?
                .replacingOccurrences(of: "/", with: "%2F").replacingOccurrences(of: ":", with: "%3A")
            if let purgeRequest { try purgeRequest(query.string!) } else { try api(query.string!) }
        }
    }

    private func api(_ url: String) throws {
        guard let apiKey, !apiKey.isEmpty else { throw ToolError("deploy: BUNNY_API_KEY is not set, so the CDN can't be purged") }
        _ = try BunnyHTTP.send("POST", url, key: apiKey, body: Data())
    }
}

/// Runs `body` over `items` on up to `Deployer.workers` threads; rethrows the first failure.
func concurrently<T>(_ items: [T], _ body: @escaping (T) throws -> Void) throws {
    guard !items.isEmpty else { return }
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = Deployer.workers
    let lock = NSLock()
    var failure: Error?
    for item in items {
        queue.addOperation {
            lock.lock()
            let failed = failure != nil
            lock.unlock()
            guard !failed else { return }
            do { try body(item) } catch {
                lock.lock()
                if failure == nil { failure = error }
                lock.unlock()
            }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    if let failure { throw failure }
}

enum BunnyHTTP {
    /// Sends one request (tests replace it).
    nonisolated(unsafe) static var transport: (URLRequest) -> Result<(Data, HTTPURLResponse), Error> = HTTP.sendResult
    /// Waits between attempts (tests replace it).
    nonisolated(unsafe) static var sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }

    /// One Bunny API call, retried with backoff on 5xx, network errors and 429
    /// (rate limited: waits as long as Retry-After asks, else backs off).
    /// `missingOK` turns a 404 into "[]" (an empty listing or absent file).
    static func send(_ method: String, _ url: String, key: String, body: Data? = nil,
                     headers: [String: String] = [:], missingOK: Bool = false) throws -> Data {
        let attempts = 6
        for attempt in 0..<attempts {
            var request = URLRequest(url: URL(string: url)!, timeoutInterval: 60)
            request.httpMethod = method
            request.httpBody = body
            request.setValue(key, forHTTPHeaderField: "AccessKey")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            var wait = pow(2, Double(attempt))
            switch transport(request) {
            case .success(let (data, response)):
                if (200..<300).contains(response.statusCode) { return data }
                if response.statusCode == 404 && missingOK { return Data("[]".utf8) }
                let retryable = response.statusCode >= 500 || response.statusCode == 429
                if !retryable || attempt == attempts - 1 {
                    throw ToolError("deploy: \(method) \(url) failed: HTTP \(response.statusCode) \(String(decoding: data.prefix(200), as: UTF8.self))")
                }
                if response.statusCode == 429 {
                    let after = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    wait = max(wait, after ?? 2)
                }
            case .failure(let error):
                if attempt == attempts - 1 { throw ToolError("deploy: \(method) \(url) failed: \(error.localizedDescription)") }
            }
            sleep(wait)
        }
        fatalError("unreachable")
    }
}

/// A folder standing in for the storage zone (tests, --against).
struct LocalZone: Zone {
    let root: URL
    var isLocal: Bool { true }

    func checksums() throws -> [String: String] { root.isDirectory ? try Deployer.localFiles(root) : [:] }

    func put(_ path: String, _ data: Data, checksum: String) throws {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target)
    }

    func delete(_ path: String) throws { try? FileManager.default.removeItem(at: root.appendingPathComponent(path)) }

    func read(_ path: String) throws -> Data? { try? Data(contentsOf: root.appendingPathComponent(path)) }
}

/// Bunny Storage HTTP API: per-directory listings with checksums.
struct BunnyZone: Zone {
    let base: String
    let key: String
    var isLocal: Bool { false }

    init(zone: String, key: String, host: String) {
        base = "https://\(host)/\(Self.quote(zone))/"
        self.key = key
    }

    static func quote(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        allowed.insert(charactersIn: "/_.-~")
        return path.addingPercentEncoding(withAllowedCharacters: allowed)!
    }

    private func request(_ method: String, _ path: String, body: Data? = nil, headers: [String: String] = [:]) throws -> Data {
        try BunnyHTTP.send(method, base + Self.quote(path), key: key, body: body, headers: headers,
                           missingOK: method == "GET" || method == "DELETE")
    }

    func checksums() throws -> [String: String] {
        var found: [String: String] = [:]
        var pending = [""]
        let lock = NSLock()
        while !pending.isEmpty {
            var next: [String] = []
            try concurrently(pending) { directory in
                let listing = try JSONSerialization.jsonObject(with: try request("GET", directory)) as? [[String: Any]] ?? []
                lock.lock()
                defer { lock.unlock() }
                for entry in listing {
                    guard let name = entry["ObjectName"] as? String, !name.hasPrefix(".") else { continue }  // the deploy manifest
                    if entry["IsDirectory"] as? Bool == true {
                        next.append(directory + name + "/")
                    } else {
                        // A missing checksum just means "re-upload it".
                        found[directory + name] = ((entry["Checksum"] as? String) ?? "").uppercased()
                    }
                }
            }
            pending = next
        }
        return found
    }

    func put(_ path: String, _ data: Data, checksum: String) throws {
        // Bunny verifies the body against Checksum and rejects a corrupt upload.
        _ = try request("PUT", path, body: data, headers: ["Checksum": checksum, "Content-Type": "application/octet-stream"])
    }

    func delete(_ path: String) throws { _ = try request("DELETE", path) }

    func read(_ path: String) throws -> Data? {
        let data = try request("GET", path)
        return data == Data("[]".utf8) ? nil : data
    }
}
