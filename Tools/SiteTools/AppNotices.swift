// Announces iComics posts inside the app.
//
// iComics (1.9 on) shows notices from its public CloudKit database at the top
// of the library, ahead of the ads. A post tagged `icomics` becomes one of
// those notices for the first week after its date, so the old posts under the
// tag never qualify, and each device drops it three hours after first showing
// it. This runs after the deploy, once the page it links to is
// live, and makes the database match the posts:
//
//   - each current post is written to a record named after its path, so
//     running again updates the notice rather than adding another, and a
//     reader who has hidden it isn't shown it again;
//   - `blog-…` records whose post has expired, lost its tag or been
//     unpublished are deleted. Notices made by hand are never touched.
//
// The record's fields are documented in PromoKit's PromoCloudEventProvider.
// Requests are signed with a CloudKit server-to-server key: CloudKit Web
// Services is the only way in without someone signing in (cktool's user
// tokens last a few hours).

import CryptoKit
import Foundation

public enum AppNoticesCommand {
    public static let help = """
        Settings come from the environment (GitHub Actions secrets and variables):

          CLOUDKIT_KEY_ID        the server-to-server key's ID
          CLOUDKIT_PRIVATE_KEY   its private key, as PEM text
          CLOUDKIT_CONTAINER     the app's container, e.g. iCloud.com.example.app
          CLOUDKIT_ENVIRONMENT   development (default) or production
          SITE_URL               default https://tim.dev

        With --dry-run and no key, lists the posts that would be announced.
        """

    public static func run(content: URL, assets: URL, dryRun: Bool) throws {
        let environment = ProcessInfo.processInfo.environment.filter { !$0.value.isEmpty }
        let notices = try AppNotice.current(content: content, assets: assets, site: environment["SITE_URL"] ?? "https://tim.dev")
        let missing = ["CLOUDKIT_KEY_ID", "CLOUDKIT_PRIVATE_KEY", "CLOUDKIT_CONTAINER"].filter { environment[$0] == nil }
        if !missing.isEmpty {
            guard dryRun else { throw ToolError("announce: missing " + missing.joined(separator: ", ")) }
            print("announce: no CloudKit key, so not checking what's there already")
            for notice in notices { print("announce: \(notice.recordName) \"\(notice.title)\" until \(notice.expires.formatted(.iso8601))") }
            if notices.isEmpty { print("announce: nothing to announce") }
            return
        }
        let database = try CloudKitDatabase(container: environment["CLOUDKIT_CONTAINER"]!,
                                            environment: environment["CLOUDKIT_ENVIRONMENT"] ?? "development",
                                            keyID: environment["CLOUDKIT_KEY_ID"]!, privateKey: environment["CLOUDKIT_PRIVATE_KEY"]!)
        try AppNotice.sync(notices, to: database, dryRun: dryRun)
    }
}

struct AppNotice {
    static let recordType = "PromoEvent"
    static let recordPrefix = "blog-"
    static let tag = "icomics"
    static let days = 7
    /// How long a device keeps a notice after first showing it, tapped or not
    /// (the week still ends it sooner).
    static let displayHours = 3
    /// The first iComics that shows notices.
    static let minimumVersion = "1.9.0"
    /// Square artwork at 3x (iComics' docs/admob-setup.md).
    static let thumbnailSide = 225

    var recordName: String
    var title: String
    var subtitle: String?
    var url: String
    var image: URL?
    var expires: Date

    /// The notices that should be up at `now`, oldest post first.
    static func current(content: URL, assets: URL, site: String, now: Date = Date()) throws -> [AppNotice] {
        try allFiles(under: content).filter { $0.pathExtension == "md" }.compactMap { file in
            guard let meta = frontMatter(try String(contentsOf: file, encoding: .utf8)),
                  meta["published"]?.lowercased() != "false",
                  (meta["tags"] ?? "").split(separator: ",").contains(where: {
                      $0.trimmingCharacters(in: .whitespaces).lowercased() == tag
                  })
            else { return nil }
            guard let title = meta["title"], !title.isEmpty, let date = meta["date"].flatMap(date), let path = meta["path"] else {
                throw ToolError("announce: \(file.lastPathComponent) needs a title, a date and a path")
            }
            let expires = date.addingTimeInterval(TimeInterval(days) * 86_400)
            guard expires > now else { return nil }

            let slug = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let root = site.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            var image: URL?
            if let source = meta["image"], !source.isEmpty {
                let file = assets.appendingPathComponent(source)
                guard file.isFile else { throw ToolError("announce: \(slug)'s image \(source) isn't in Assets") }
                image = file
            }
            return AppNotice(recordName: recordPrefix + slug.replacingOccurrences(of: "/", with: "-"), title: title,
                             subtitle: meta["subtitle"].flatMap { $0.isEmpty ? nil : $0 }, url: "\(root)/\(slug)/", image: image,
                             expires: expires)
        }
    }

    /// The leading `---` block, split on each line's first colon, as the generator reads it.
    static func frontMatter(_ text: String) -> [String: String]? {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
        var meta: [String: String] = [:]
        for line in lines[1..<end] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            meta[line[..<colon].trimmingCharacters(in: .whitespaces)] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return meta
    }

    /// Post dates are local with no offset. Read them as Tokyo time: Perth is
    /// an hour behind, which doesn't matter to a week-long notice.
    static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)
    }

    static func sync(_ notices: [AppNotice], to database: CloudKitDatabase, dryRun: Bool) throws {
        let existing = Set(try database.recordNames(ofType: recordType).filter { $0.hasPrefix(recordPrefix) })
        let stale = existing.subtracting(notices.map(\.recordName)).sorted()
        for notice in notices {
            print((existing.contains(notice.recordName) ? "update: " : "announce: ") + "\(notice.recordName) \"\(notice.title)\"")
        }
        for name in stale { print("withdraw: \(name)") }
        if notices.isEmpty && stale.isEmpty { print("announce: nothing to announce or withdraw") }
        guard !dryRun else { return }

        var operations: [[String: Any]] = []
        for notice in notices {
            var fields = notice.fields
            if let image = notice.image {
                let asset = try database.upload(try thumbnail(image), recordName: notice.recordName, recordType: recordType, field: "thumbnail")
                fields["thumbnail"] = ["value": asset]
            }
            // forceReplace clears any field left out, such as a subtitle the post no longer has.
            operations.append(["operationType": "forceReplace",
                               "record": ["recordName": notice.recordName, "recordType": recordType, "fields": fields] as [String: Any]])
        }
        operations += stale.map { ["operationType": "forceDelete", "record": ["recordName": $0]] }
        try database.modify(operations)
    }

    /// Everything but the thumbnail. There's no startDate: the notice goes up
    /// as soon as it's written.
    var fields: [String: Any] {
        var fields: [String: Any] = [
            "type": ["value": "announcement"],  // exactly this: the app ignores other types
            "title": ["value": title],
            "url": ["value": url],
            "minVersion": ["value": Self.minimumVersion],
            "expirationDate": ["value": Int64(expires.timeIntervalSince1970 * 1000)],
            "localDurationHours": ["value": Self.displayHours],
        ]
        if let subtitle { fields["subtitle"] = ["value": subtitle] }
        return fields
    }

    /// The middle of the picture, square; the app rounds the corners.
    static func thumbnail(_ file: URL) throws -> Data {
        let data = try Data(contentsOf: file)
        let image = try ImageDecoding.decode(data).oriented(try ImageDecoding.info(data).orientation)
        let side = min(image.width, image.height), left = (image.width - side) / 2, top = (image.height - side) / 2
        var pixels: [UInt8] = []
        pixels.reserveCapacity(side * side * 4)
        for y in top..<(top + side) {
            let start = (y * image.width + left) * 4
            pixels += image.pixels[start..<(start + side * 4)]
        }
        let square = Bitmap(width: side, height: side, pixels: pixels, hasAlpha: image.hasAlpha, iccProfile: image.iccProfile)
        let small = side > thumbnailSide ? square.resized(width: thumbnailSide, height: thumbnailSide) : square
        return Data(small.hasAlpha ? PNGEncoder.encode(small) : try JPEGEncoder.encode(small, quality: 90, chroma: .full))
    }
}

/// CloudKit Web Services, for a container's public database.
struct CloudKitDatabase {
    static let host = "https://api.apple-cloudkit.com"
    static let maximumOperations = 200

    let path: String
    let keyID: String
    let key: P256.Signing.PrivateKey
    /// Sends one request (tests replace it).
    var transport: (URLRequest) -> Result<(Data, HTTPURLResponse), Error> = HTTP.sendResult
    /// Waits between attempts (tests replace it).
    var sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }

    init(container: String, environment: String, keyID: String, privateKey: String) throws {
        guard ["development", "production"].contains(environment) else {
            throw ToolError("announce: CLOUDKIT_ENVIRONMENT must be development or production")
        }
        path = "/database/1/\(container)/\(environment)/public"
        self.keyID = keyID
        // openssl can put an EC PARAMETERS block first; CryptoKit wants only the key.
        guard let start = privateKey.range(of: #"-----BEGIN (EC )?PRIVATE KEY-----"#, options: .regularExpression),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: String(privateKey[start.lowerBound...]))
        else { throw ToolError("announce: CLOUDKIT_PRIVATE_KEY isn't a P-256 private key in PEM form") }
        self.key = key
    }

    func recordNames(ofType type: String) throws -> [String] {
        var names: [String] = []
        var marker: String?
        repeat {
            var body: [String: Any] = ["query": ["recordType": type], "desiredKeys": ["title"]]
            if let marker { body["continuationMarker"] = marker }
            let response = try post("records/query", body)
            names += (response["records"] as? [[String: Any]] ?? []).compactMap { $0["recordName"] as? String }
            marker = response["continuationMarker"] as? String
        } while marker != nil
        return names
    }

    /// Uploads a file for one record's asset field; returns the field's value.
    func upload(_ data: Data, recordName: String, recordType: String, field: String) throws -> [String: Any] {
        let token = ["recordName": recordName, "recordType": recordType, "fieldName": field]
        let response = try post("assets/upload", ["tokens": [token]])
        guard let address = (response["tokens"] as? [[String: Any]])?.first?["url"] as? String, let url = URL(string: address) else {
            throw ToolError("announce: CloudKit gave no upload address for \(recordName)'s \(field)")
        }
        // The address carries its own authorisation, so this one isn't signed.
        let uploaded = try send("asset upload") {
            var request = URLRequest(url: url, timeoutInterval: 60)
            request.httpMethod = "POST"
            request.httpBody = data
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return request
        }
        guard let asset = uploaded["singleFile"] as? [String: Any] else {
            throw ToolError("announce: CloudKit didn't confirm the upload of \(recordName)'s \(field)")
        }
        return asset
    }

    func modify(_ operations: [[String: Any]]) throws {
        var failures: [String] = []
        for start in stride(from: 0, to: operations.count, by: Self.maximumOperations) {
            let batch = Array(operations[start..<min(start + Self.maximumOperations, operations.count)])
            let response = try post("records/modify", ["operations": batch])
            guard let records = response["records"] as? [[String: Any]], records.count == batch.count else {
                throw ToolError("announce: CloudKit's reply doesn't cover every record")
            }
            // Each record succeeds or fails alone, under an overall HTTP 200.
            failures += records.compactMap { record in
                guard let code = record["serverErrorCode"] as? String else { return nil }
                return "\(record["recordName"] as? String ?? "?"): \(code) \(record["reason"] as? String ?? "")"
            }
        }
        if !failures.isEmpty { throw ToolError("announce: CloudKit refused " + failures.joined(separator: "; ")) }
    }

    /// What gets signed: the date, the body's SHA-256 and the path, joined by colons.
    static func message(date: String, body: Data, path: String) -> Data {
        Data("\(date):\(Data(SHA256.hash(data: body)).base64EncodedString()):\(path)".utf8)
    }

    private func post(_ operation: String, _ body: [String: Any]) throws -> [String: Any] {
        let path = "\(self.path)/\(operation)"
        let body = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return try send(operation) {
            // Signed afresh for each attempt: a signature lasts ten minutes.
            let date = Date().formatted(.iso8601)
            var request = URLRequest(url: URL(string: Self.host + path)!, timeoutInterval: 60)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(keyID, forHTTPHeaderField: "X-Apple-CloudKit-Request-KeyID")
            request.setValue(date, forHTTPHeaderField: "X-Apple-CloudKit-Request-ISO8601Date")
            let signature = try key.signature(for: Self.message(date: date, body: body, path: path))
            request.setValue(signature.derRepresentation.base64EncodedString(), forHTTPHeaderField: "X-Apple-CloudKit-Request-SignatureV1")
            return request
        }
    }

    /// Sends a request, retrying server errors, rate limits and network failures.
    private func send(_ name: String, _ request: () throws -> URLRequest) throws -> [String: Any] {
        let attempts = 5
        for attempt in 0..<attempts {
            let last = attempt == attempts - 1
            switch transport(try request()) {
            case .success(let (data, response)):
                if (200..<300).contains(response.statusCode) {
                    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw ToolError("announce: \(name) returned something other than JSON")
                    }
                    return object
                }
                if last || !(response.statusCode >= 500 || response.statusCode == 429) {
                    throw ToolError("announce: \(name) failed: HTTP \(response.statusCode) \(String(decoding: data.prefix(300), as: UTF8.self))")
                }
            case .failure(let error):
                if last { throw ToolError("announce: \(name) failed: \(error.localizedDescription)") }
            }
            sleep(pow(2, Double(attempt)))
        }
        fatalError("unreachable")
    }
}
