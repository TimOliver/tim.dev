// Byte-level views of JPEG and PNG files: their segments and chunks, the
// colour profile they carry, and how a JPEG was encoded. Reading the
// structure directly (rather than through a decoder) is what lets metadata be
// removed without re-encoding a single pixel.

import Foundation
import zlib

// MARK: - JPEG

struct JPEGFile {
    /// One marker segment before or between scans. `bytes` is the whole
    /// segment, marker included; `payload` is what follows the length.
    struct Segment {
        let marker: UInt8
        let bytes: ArraySlice<UInt8>
        var payload: ArraySlice<UInt8> { bytes.dropFirst(4) }

        func payloadStarts(with prefix: String) -> Bool {
            payload.starts(with: Array(prefix.utf8))
        }
    }

    /// The file in order: segments, and the entropy-coded data after each
    /// SOS (kept as opaque `.scanData` pieces).
    enum Piece {
        case segment(Segment)
        case scanData(ArraySlice<UInt8>)
    }

    let pieces: [Piece]
    /// Bytes after the EOI marker (multi-picture extras, appended thumbnails).
    let trailing: ArraySlice<UInt8>

    var segments: [Segment] {
        pieces.compactMap { if case .segment(let segment) = $0 { return segment } else { return nil } }
    }

    init(_ bytes: [UInt8]) throws {
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { throw ToolError("not a JPEG") }
        var pieces: [Piece] = [.segment(Segment(marker: 0xD8, bytes: bytes[0..<2]))]
        var i = 2
        while true {
            // Markers may be preceded by any number of 0xFF fill bytes.
            guard i < bytes.count, bytes[i] == 0xFF else { throw ToolError("corrupt JPEG: expected a marker at byte \(i)") }
            var m = i
            while m < bytes.count, bytes[m] == 0xFF { m += 1 }
            guard m < bytes.count else { throw ToolError("corrupt JPEG: truncated") }
            let marker = bytes[m]
            if marker == 0xD9 {
                pieces.append(.segment(Segment(marker: marker, bytes: bytes[i...m])))
                i = m + 1
                break
            }
            if (0xD0...0xD7).contains(marker) || marker == 0x01 {
                pieces.append(.segment(Segment(marker: marker, bytes: bytes[i...m])))
                i = m + 1
                continue
            }
            guard m + 2 < bytes.count else { throw ToolError("corrupt JPEG: truncated") }
            let length = Int(bytes[m + 1]) << 8 | Int(bytes[m + 2])
            let end = m + 1 + length
            guard length >= 2, end <= bytes.count else { throw ToolError("corrupt JPEG: segment overruns the file") }
            pieces.append(.segment(Segment(marker: marker, bytes: bytes[i..<end])))
            i = end
            if marker == 0xDA {
                // Entropy-coded data runs to the next marker that isn't a
                // stuffed 0xFF00 or a restart marker.
                var j = i
                while j + 1 < bytes.count {
                    if bytes[j] == 0xFF, bytes[j + 1] != 0x00, !(0xD0...0xD7).contains(bytes[j + 1]), bytes[j + 1] != 0xFF {
                        break
                    }
                    j += 1
                }
                guard j + 1 < bytes.count else { throw ToolError("corrupt JPEG: no end of image") }
                pieces.append(.scanData(bytes[i..<j]))
                i = j
            }
        }
        self.pieces = pieces
        trailing = bytes[i...]
    }

    /// The frame header: SOF0-SOF15, except DHT (C4), JPG (C8) and DAC (CC).
    var frame: Segment? {
        segments.first { (0xC0...0xCF).contains($0.marker) && ![0xC4, 0xC8, 0xCC].contains($0.marker) }
    }

    var isProgressive: Bool { [0xC2, 0xC6, 0xCA, 0xCE].contains(frame?.marker ?? 0) }

    /// Each component's (id, horizontal, vertical sampling factor, table).
    var components: [(id: UInt8, h: Int, v: Int, table: Int)] {
        guard let frame else { return [] }
        let p = Array(frame.payload)
        guard p.count >= 6 else { return [] }
        let count = Int(p[5])
        return (0..<count).compactMap { c in
            let o = 6 + c * 3
            guard o + 2 < p.count else { return nil }
            return (p[o], Int(p[o + 1] >> 4), Int(p[o + 1] & 0x0F), Int(p[o + 2]))
        }
    }

    /// True for a three-component JPEG with no chroma subsampling (4:4:4).
    var isFullChroma: Bool {
        let c = components
        return c.count == 3 && c.allSatisfy { $0.h == 1 && $0.v == 1 }
    }

    /// The quantization tables by id, in zigzag order (as stored).
    var quantizationTables: [Int: [UInt16]] {
        var tables: [Int: [UInt16]] = [:]
        for segment in segments where segment.marker == 0xDB {
            var p = Array(segment.payload)[...]
            while let header = p.first {
                let wide = header >> 4 != 0, id = Int(header & 0x0F)
                p = p.dropFirst()
                let size = wide ? 128 : 64
                guard p.count >= size else { break }
                let values = Array(p.prefix(size))
                tables[id] = wide
                    ? stride(from: 0, to: 128, by: 2).map { UInt16(values[$0]) << 8 | UInt16(values[$0 + 1]) }
                    : values.map(UInt16.init)
                p = p.dropFirst(size)
            }
        }
        return tables
    }

    /// The embedded ICC profile, reassembled from its APP2 chunks.
    var iccProfile: [UInt8]? {
        let header = Array("ICC_PROFILE\0".utf8)
        let chunks = segments
            .filter { $0.marker == 0xE2 && $0.payload.starts(with: header) && $0.payload.count > 14 }
            .map { (sequence: $0.payload[$0.payload.startIndex + 12], data: $0.payload.dropFirst(14)) }
            .sorted { $0.sequence < $1.sequence }
        guard !chunks.isEmpty else { return nil }
        return chunks.flatMap(\.data)
    }

    /// The APP2 segments that carry `profile` (each chunk at most 65519 bytes).
    static func iccSegments(_ profile: [UInt8]) -> [[UInt8]] {
        let size = 65_519
        let count = (profile.count + size - 1) / size
        let header = Array("ICC_PROFILE\0".utf8)
        return (0..<count).map { n -> [UInt8] in
            let chunk: ArraySlice<UInt8> = profile[(n * size)..<min(profile.count, (n + 1) * size)]
            return header + [UInt8(n + 1), UInt8(count)] + Array(chunk)
        }
    }
}

// MARK: - PNG

struct PNGFile {
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    struct Chunk {
        let type: String
        /// The whole chunk: length, type, data and CRC.
        let bytes: ArraySlice<UInt8>
        var data: ArraySlice<UInt8> { bytes.dropFirst(8).dropLast(4) }
    }

    let chunks: [Chunk]

    init(_ bytes: [UInt8]) throws {
        guard bytes.starts(with: PNGFile.signature) else { throw ToolError("not a PNG") }
        var chunks: [Chunk] = []
        var i = 8
        while i + 8 <= bytes.count {
            let length = bytes[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            let end = i + 12 + length
            guard end <= bytes.count else { throw ToolError("corrupt PNG: chunk overruns the file") }
            let type = String(decoding: bytes[i + 4..<i + 8], as: UTF8.self)
            chunks.append(Chunk(type: type, bytes: bytes[i..<end]))
            i = end
            if type == "IEND" { break }
        }
        guard chunks.first?.type == "IHDR", chunks.last?.type == "IEND" else { throw ToolError("corrupt PNG: missing IHDR or IEND") }
        self.chunks = chunks
    }

    var isAnimated: Bool { chunks.contains { $0.type == "acTL" } }

    /// The ICC profile from iCCP, inflated.
    var iccProfile: [UInt8]? {
        guard let chunk = chunks.first(where: { $0.type == "iCCP" }) else { return nil }
        let data = Array(chunk.data)
        guard let nul = data.firstIndex(of: 0), nul + 2 <= data.count else { return nil }
        return inflate(Array(data[(nul + 2)...]))
    }

    /// One chunk's bytes: length, type, data, CRC.
    static func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        let typeBytes = Array(type.utf8)
        var out = withUnsafeBytes(of: UInt32(data.count).bigEndian, Array.init)
        out += typeBytes + data
        let crc = (typeBytes + data).withUnsafeBufferPointer { UInt32(crc32(0, $0.baseAddress, uInt($0.count))) }
        out += withUnsafeBytes(of: crc.bigEndian, Array.init)
        return out
    }
}

// MARK: - zlib

/// zlib-wrapped deflate at maximum compression (what libpng does for an
/// "optimized" PNG). `filtered` picks Z_FILTERED, libpng's choice for
/// filtered image rows.
func deflate(_ input: [UInt8], filtered: Bool = false) -> [UInt8] {
    var stream = z_stream()
    guard deflateInit2_(&stream, 9, Z_DEFLATED, 15, 9, filtered ? Z_FILTERED : Z_DEFAULT_STRATEGY,
                        ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return [] }
    defer { deflateEnd(&stream) }
    var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(input.count))))
    var input = input
    let written: Int = input.withUnsafeMutableBufferPointer { source in
        output.withUnsafeMutableBufferPointer { destination in
            stream.next_in = source.baseAddress
            stream.avail_in = uInt(source.count)
            stream.next_out = destination.baseAddress
            stream.avail_out = uInt(destination.count)
            return deflate(&stream, Z_FINISH) == Z_STREAM_END ? Int(stream.total_out) : -1
        }
    }
    return written < 0 ? [] : Array(output[..<written])
}

func inflate(_ input: [UInt8]) -> [UInt8]? {
    var stream = z_stream()
    guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
    defer { inflateEnd(&stream) }
    var input = input
    var output: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    return input.withUnsafeMutableBufferPointer { source -> [UInt8]? in
        stream.next_in = source.baseAddress
        stream.avail_in = uInt(source.count)
        while true {
            let status: Int32 = buffer.withUnsafeMutableBufferPointer { b in
                stream.next_out = b.baseAddress
                stream.avail_out = uInt(b.count)
                return zlib.inflate(&stream, Z_NO_FLUSH)
            }
            output += buffer[0..<(buffer.count - Int(stream.avail_out))]
            if status == Z_STREAM_END { return output }
            if status != Z_OK { return nil }
        }
    }
}
