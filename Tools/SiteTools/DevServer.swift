// A static file server that disables all client caching - for iterating on
// CSS/JS in the build output, where iOS Safari aggressively re-serves stale
// copies from Last-Modified revalidation.
//
//     Scripts/site serve [path] [port]      # default: Build on port 8000
//
// Each request resolves against the folder's path afresh, so it survives
// `swift run IgniteStarter` wiping and recreating Build/. Connections are
// handled concurrently: image-heavy pages fetch dozens of assets in parallel,
// and a stalled connection (iOS Safari over LAN) mustn't wedge the rest.

import Foundation
import Network

public enum DevServer {
    public static func serve(_ root: URL, port: UInt16) throws -> Int32 {
        guard root.isDirectory else { throw ToolError("error: \(root.path) is not a directory") }
        let listener: NWListener
        do { listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!) } catch {
            throw ToolError("error: can't listen on port \(port): \(error)")
        }
        let queue = DispatchQueue(label: "dev-server", attributes: .concurrent)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            receive(connection, root: root.standardizedFileURL, buffer: Data())
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                printError("error: \(error)")
                exit(1)
            }
        }
        listener.start(queue: queue)
        print("serving \(root.standardizedFileURL.path) on http://localhost:\(port)/ (no-cache)")
        dispatchMain()
    }

    /// Reads one request (headers only; bodies are ignored), answers it, and
    /// waits for the next on the same connection.
    private static func receive(_ connection: NWConnection, root: URL, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
            var buffer = buffer
            if let data { buffer += data }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let rest = Data(buffer[end.upperBound...])
                let response = respond(to: head, root: root)
                connection.send(content: response.data, completion: .contentProcessed { _ in
                    if response.close { connection.cancel() } else { receive(connection, root: root, buffer: rest) }
                })
                return
            }
            if complete || error != nil || buffer.count > 1 << 20 { connection.cancel() } else { receive(connection, root: root, buffer: buffer) }
        }
    }

    struct Response {
        var data: Data
        var close: Bool
    }

    static func respond(to head: String, root: URL) -> Response {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ").map(String.init) ?? []
        guard parts.count >= 2 else { return response(400, "Bad Request", close: true) }
        let method = parts[0], target = parts[1]
        let close = lines.contains { $0.lowercased().hasPrefix("connection:") && $0.lowercased().contains("close") }
        guard method == "GET" || method == "HEAD" else { return response(501, "Not Implemented", close: close) }

        let rawPath = String(target.prefix { $0 != "?" && $0 != "#" })
        guard let decoded = rawPath.removingPercentEncoding, !decoded.split(separator: "/").contains("..") else {
            return response(404, "Not Found", close: close)
        }
        var file = root.appendingPathComponent(String(decoded.drop { $0 == "/" }))
        if file.isDirectory {
            // As Python's http.server: a folder without its slash redirects.
            if !rawPath.hasSuffix("/") {
                let query = target.dropFirst(rawPath.count)
                return response(301, "Moved Permanently", headers: ["Location": rawPath + "/" + query], close: close)
            }
            file.appendPathComponent("index.html")
        }
        guard file.isFile, let body = try? Data(contentsOf: file) else {
            // The site's own 404 page, as Bunny serves it.
            let page = try? Data(contentsOf: root.appendingPathComponent("404.html"))
            log(method, target, 404)
            return response(404, "Not Found", body: page ?? Data("Not Found\n".utf8),
                            type: page == nil ? "text/plain" : "text/html; charset=utf-8", head: method == "HEAD", close: close)
        }
        log(method, target, 200)
        return response(200, "OK", body: body, type: contentType(file.pathExtension), head: method == "HEAD", close: close)
    }

    private static func log(_ method: String, _ target: String, _ status: Int) {
        print("\(method) \(target) \(status)")
        fflush(stdout)
    }

    private static func response(_ status: Int, _ reason: String, body: Data = Data(), type: String = "text/plain",
                                 headers: [String: String] = [:], head: Bool = false, close: Bool) -> Response {
        var lines = ["HTTP/1.1 \(status) \(reason)",
                     "Content-Type: \(type)",
                     "Content-Length: \(body.count)",
                     "Cache-Control: no-store, no-cache, must-revalidate, max-age=0",
                     "Pragma: no-cache",
                     "Expires: 0",
                     "Connection: \(close ? "close" : "keep-alive")"]
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { lines.append("\(name): \(value)") }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if !head { data += body }
        return Response(data: data, close: close)
    }

    static func contentType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "json", "webmanifest": return "application/json"
        case "xml": return "application/xml"
        case "txt": return "text/plain; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }
}
