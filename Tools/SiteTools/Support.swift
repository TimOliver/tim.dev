// Shared plumbing for the `site` tools: where the repo is, failures that end a
// command with a message, and file helpers.

import CryptoKit
import Foundation

/// A failure that ends the current command: the message is printed to stderr
/// and the process exits non-zero.
public struct ToolError: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String) { description = message }
}

public enum Repo {
    /// The repository root, from this source file's location
    /// (Tools/SiteTools/Support.swift). The tools always run from a checkout.
    public static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

/// Prints to stderr.
func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

extension URL {
    /// `path` relative to `base`, with forward slashes ("img/a.jpg"), or the
    /// full path when it isn't inside `base`.
    func relativePath(from base: URL) -> String {
        let me = standardizedFileURL.path, root = base.standardizedFileURL.path
        if me == root { return "" }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return me.hasPrefix(prefix) ? String(me.dropFirst(prefix.count)) : me
    }

    var isDirectory: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    var isFile: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
    }

    var fileSize: Int {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
    }
}

/// Every file under `root` (hidden ones included), sorted by path. Symlinked
/// directories aren't followed.
func allFiles(under root: URL, includingDirectories: Bool = false) -> [URL] {
    guard let walker = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []
    ) else { return [] }
    var found: [URL] = []
    for case let url as URL in walker {
        let directory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if !directory || includingDirectories { found.append(url.standardizedFileURL) }
    }
    return found.sorted { $0.path < $1.path }
}

func sha256Hex(_ data: some DataProtocol, uppercase: Bool = false) -> String {
    let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return uppercase ? hex.uppercased() : hex
}

/// Writes `data` beside `url` and renames it into place, so a failed or
/// interrupted write never leaves half a file. `mode` defaults to 0644; pass
/// `copyingModeOf` to keep an existing file's permissions.
func writeAtomically(_ data: Data, to url: URL, copyingModeOf original: URL? = nil) throws {
    let directory = url.deletingLastPathComponent()
    let temporary = directory.appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temporary) }
    try data.write(to: temporary)
    var mode: NSNumber = 0o644
    if let original, let existing = (try? FileManager.default.attributesOfItem(atPath: original.path))?[.posixPermissions] as? NSNumber {
        mode = existing
    }
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
    if rename(temporary.path, url.path) != 0 {
        throw ToolError("couldn't replace \(url.path): \(String(cString: strerror(errno)))")
    }
}

/// A JSON value for the small files the tools write (the media manifest and
/// its cache).
enum JSON {
    case string(String)
    case int(Int)
    case object([String: JSON])

    /// Sorted keys, two-space indent, `"key": value` and a trailing newline:
    /// the same bytes Python's `json.dumps(indent=2, sort_keys=True)` wrote,
    /// so the committed manifest keeps its format.
    var pretty: Data { Data((render(indent: "") + "\n").utf8) }

    private func render(indent: String) -> String {
        switch self {
        case .string(let value): return JSON.quote(value)
        case .int(let value): return String(value)
        case .object(let members):
            if members.isEmpty { return "{}" }
            let inner = indent + "  "
            let lines = members.keys.sorted().map { "\(inner)\(JSON.quote($0)): \(members[$0]!.render(indent: inner))" }
            return "{\n" + lines.joined(separator: ",\n") + "\n\(indent)}"
        }
    }

    /// Python's default `ensure_ascii`: non-ASCII as \uXXXX (UTF-16 units).
    private static func quote(_ text: String) -> String {
        var out = "\""
        for unit in text.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x20..<0x7F: out.unicodeScalars.append(Unicode.Scalar(unit)!)
            default: out += String(format: "\\u%04x", unit)
            }
        }
        return out + "\""
    }
}
