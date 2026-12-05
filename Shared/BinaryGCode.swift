import Compression
import Foundation

/// PrusaSlicer's binary G-code (`.bgcode`), the default for Prusa's MK4, CORE One and XL
/// profiles. The file is a 10-byte header, then a run of blocks:
/// ```
/// "GCDE"  version: u32  checksum type: u16        (little-endian throughout)
/// type: u16  compression: u16  uncompressed size: u32  [compressed size: u32]
/// parameters (2 bytes; 6 for a thumbnail)  data  [CRC32: u32]
/// ```
/// Metadata blocks come first (file, printer, thumbnails, print, slicer), then the G-code
/// itself split across many blocks. PrusaSlicer 2.9 writes metadata with Deflate and the
/// G-code with heatshrink, MeatPack-encoded inside that.
///
/// Rather than parse G-code twice, this turns a file back into the text the slicer would
/// have written, for `GCodeParser` to read like any other: metadata as `; key = value`
/// comments, then the moves. Specification: github.com/prusa3d/libbgcode.
enum BinaryGCode {
    static func isBinary(_ data: Data) -> Bool {
        data.starts(with: [0x47, 0x43, 0x44, 0x45])   // "GCDE"
    }

    enum BlockType: UInt16 {
        case fileMetadata = 0, gcode, slicerMetadata, printerMetadata, printMetadata, thumbnail
    }

    struct Block {
        var type: UInt16
        var compression: UInt16
        var uncompressedSize: Int
        /// The block's encoding, or for a thumbnail its image format.
        var encoding: UInt16
        var width = 0
        var height = 0
        /// Where the stored (possibly compressed) data sits in the file.
        var data: Range<Int>
    }

    /// A decoded block larger than this is taken for a damaged file rather than allocated.
    /// PrusaSlicer writes 64 KB of G-code a block.
    static let largestBlock = 64 << 20

    /// Calls `body` with each block in file order until it returns false. A block cut off
    /// by the end of `bytes` ends the walk without an error, so the front of a file is
    /// enough to reach its thumbnails.
    static func forEachBlock(in bytes: UnsafeBufferPointer<UInt8>, _ body: (Block) throws -> Bool) throws {
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int {
            Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        guard bytes.count >= 10, bytes.starts(with: [0x47, 0x43, 0x44, 0x45]), u32(4) == 1 else {
            throw GCodeParser.ParseError.unreadable
        }
        let checksumSize = u16(8) == 1 ? 4 : 0
        var p = 10
        while p + 8 <= bytes.count {
            let type = u16(p), compression = u16(p + 2), uncompressed = u32(p + 4)
            var header = 8
            var stored = uncompressed
            if compression != 0 {
                guard p + 12 <= bytes.count else { return }
                stored = u32(p + 8)
                header = 12
            }
            guard uncompressed <= largestBlock, stored <= largestBlock else {
                throw GCodeParser.ParseError.unreadable
            }
            let parameters = type == BlockType.thumbnail.rawValue ? 6 : 2
            let start = p + header + parameters
            let end = start + stored
            guard end + checksumSize <= bytes.count else { return }
            var block = Block(type: type, compression: compression, uncompressedSize: uncompressed,
                              encoding: u16(p + header), data: start..<end)
            if parameters == 6 {
                block.width = Int(u16(p + header + 2))
                block.height = Int(u16(p + header + 4))
            }
            guard try body(block) else { return }
            p = end + checksumSize
        }
    }

    /// A block's data with its compression undone.
    static func contents(of block: Block, in bytes: UnsafeBufferPointer<UInt8>) throws -> [UInt8] {
        let stored = UnsafeBufferPointer(rebasing: bytes[block.data])
        switch block.compression {
        case 0: return Array(stored)
        case 1: return try inflate(stored, size: block.uncompressedSize)
        case 2: return heatshrink(stored, windowBits: 11, lookaheadBits: 4, size: block.uncompressedSize)
        case 3: return heatshrink(stored, windowBits: 12, lookaheadBits: 4, size: block.uncompressedSize)
        default: throw GCodeParser.ParseError.unreadable
        }
    }

    /// The file as G-code text, handed to `body` a piece at a time, each piece ending at a
    /// line break. Metadata comes first, as comments. Stops early when `body` returns false.
    static func decode(_ data: Data, _ body: (UnsafeBufferPointer<UInt8>) -> Bool) throws {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var carry: [UInt8] = []
            var stopped = false
            try forEachBlock(in: bytes) { block in
                guard let type = BlockType(rawValue: block.type), type != .thumbnail else { return true }
                var text = carry
                carry = []
                let contents = try contents(of: block, in: bytes)
                if type == .gcode {
                    switch block.encoding {
                    case 0: text += contents
                    case 1, 2: text += MeatPack.decode(contents)
                    default: throw GCodeParser.ParseError.unreadable
                    }
                } else if block.encoding == 0 {               // INI; 1 is JSON, not needed
                    text += comments(fromMetadata: contents)
                }
                // Hand over whole lines only: a block can end partway through one.
                guard let lastBreak = text.lastIndex(of: 0x0A) else {
                    carry = text
                    return true
                }
                carry = Array(text[(lastBreak + 1)...])
                stopped = !text.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[...lastBreak])) }
                return !stopped
            }
            if !stopped, !carry.isEmpty {
                carry.append(0x0A)
                _ = carry.withUnsafeBufferPointer { body($0) }
            }
        }
    }

    /// `key=value` lines as the `; key = value` comments a text G-code file carries, which
    /// is where `GCodeParser` looks for settings. The producer becomes the "generated by"
    /// line that names the slicer.
    static func comments(fromMetadata ini: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        for line in ini.split(separator: 0x0A) {
            guard let eq = line.firstIndex(of: 0x3D) else { continue }
            let key = line[..<eq]
            let value = line[(eq + 1)...]
            if key.elementsEqual("Producer".utf8) {
                out += Array("; generated by ".utf8) + value + [0x0A]
            } else {
                out += Array("; ".utf8) + key + Array(" = ".utf8) + value + [0x0A]
            }
        }
        return out
    }

    /// The largest PNG or JPEG thumbnail in the file. QOI is skipped: ImageIO can't read it.
    static func thumbnail(in data: Data) -> GCodeParser.EmbeddedThumbnail? {
        var best: GCodeParser.EmbeddedThumbnail?
        try? data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            try forEachBlock(in: bytes) { block in
                // Thumbnails come before the G-code; there's nothing more to find after.
                if block.type == BlockType.gcode.rawValue { return false }
                guard block.type == BlockType.thumbnail.rawValue, block.encoding <= 1,
                      block.width * block.height > (best.map { $0.width * $0.height } ?? 0) else { return true }
                if let image = try? contents(of: block, in: bytes) {
                    best = GCodeParser.EmbeddedThumbnail(width: block.width, height: block.height, data: Data(image))
                }
                return true
            }
        }
        return best
    }

    // MARK: Compression

    /// Deflate inside a zlib wrapper. Apple's `COMPRESSION_ZLIB` reads the raw stream, so
    /// the two-byte header is skipped; the checksum after the stream is never reached.
    static func inflate(_ source: UnsafeBufferPointer<UInt8>, size: Int) throws -> [UInt8] {
        guard size > 0 else { return [] }
        guard source.count > 2, let base = source.baseAddress else { throw GCodeParser.ParseError.unreadable }
        var out = [UInt8](repeating: 0, count: size)
        let written = out.withUnsafeMutableBufferPointer {
            compression_decode_buffer($0.baseAddress!, size, base + 2, source.count - 2, nil, COMPRESSION_ZLIB)
        }
        guard written == size else { throw GCodeParser.ParseError.unreadable }
        return out
    }

    /// heatshrink, an LZSS variant for small machines. The bitstream is read most
    /// significant bit first: a 1 bit and eight bits of literal byte, or a 0 bit, a
    /// `windowBits` distance back and a `lookaheadBits` length, each stored minus one.
    /// There's no end marker; trailing padding bits could read as a match, so the output
    /// stops at the size the block header gives.
    static func heatshrink(_ source: UnsafeBufferPointer<UInt8>, windowBits: Int, lookaheadBits: Int, size: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(size)
        var byte = 0
        var bit = 7
        func read(_ count: Int) -> Int? {
            var value = 0
            for _ in 0..<count {
                guard byte < source.count else { return nil }
                value = value << 1 | Int(source[byte] >> bit & 1)
                if bit == 0 { bit = 7; byte += 1 } else { bit -= 1 }
            }
            return value
        }
        while out.count < size, let tag = read(1) {
            if tag == 1 {
                guard let literal = read(8) else { break }
                out.append(UInt8(literal))
            } else {
                guard let index = read(windowBits), let count = read(lookaheadBits) else { break }
                let distance = index + 1
                for _ in 0...count where out.count < size {
                    // The window starts out zeroed, so a match reaching before the start
                    // of the output reads zeros.
                    out.append(distance <= out.count ? out[out.count - distance] : 0)
                }
            }
        }
        return out
    }
}

/// MeatPack packs two of the 15 commonest G-code characters into one byte, one per nibble,
/// low nibble first. Nibble 0xF means the character didn't fit and follows whole. A lone
/// 0xFF is a byte with both characters escaped; 0xFF 0xFF and a byte make a command.
///
/// PrusaSlicer also drops the spaces between a G command's parameters ("no spaces" mode,
/// where nibble 0xB means `E` instead of a space) and the decoder puts them back. This
/// follows libbgcode's decoder, quirks included, so the text matches what the slicer wrote.
enum MeatPack {
    private static let table: [UInt8] = Array("0123456789. \nGX".utf8)
    /// Indexed by character: whether it's a G command parameter that takes a space before it.
    private static let gParameters: [Bool] = {
        var table = [Bool](repeating: false, count: 256)
        for c in "XYZEFIJRSGPWHCA".utf8 { table[Int(c)] = true }
        return table
    }()

    static func decode(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count * 2)
        var packing = false
        var noSpaces = false
        var signal = false
        var command = false
        var wholeToCome = 0
        var held: UInt8?
        var addSpaces = false
        var last: UInt8 = 0x0A               // as if after a line break: the start of a line
        let parameters = gParameters

        func emit(_ c: UInt8) {
            var startsGLine = false
            if c == 0x47, last == 0x0A {                                    // 'G' starting a line
                addSpaces = true
                startsGLine = true
            } else if c == 0x0A || c == 0x20 {
                addSpaces = false
            }
            if !startsGLine, addSpaces, parameters[Int(c)] { out.append(0x20) }
            // Never two line breaks running: the encoder pads an odd-length line with one.
            if c == 0x0A, last == 0x0A { return }
            out.append(c)
            last = c
        }
        func character(_ nibble: UInt8) -> UInt8 {
            nibble == 0xB && noSpaces ? 0x45 : table[Int(nibble)]               // 'E'
        }
        func receive(_ c: UInt8) {
            guard packing else { emit(c); return }
            if wholeToCome > 0 {
                emit(c)
                if let h = held { emit(h); held = nil }
                wholeToCome -= 1
                return
            }
            let low = c & 0xF, high = c >> 4
            if low == 0xF {
                wholeToCome += 1
                if high == 0xF { wholeToCome += 1 } else { held = character(high) }
            } else {
                let first = character(low)
                emit(first)
                // A line break ends the pair: the other nibble is padding.
                if first != 0x0A {
                    if high == 0xF { wholeToCome += 1 } else { emit(character(high)) }
                }
            }
        }

        for b in input {
            if b == 0xFF {
                if signal { command = true; signal = false } else { signal = true }
                continue
            }
            if command {
                switch b {
                case 251: packing = true
                case 250, 249: packing = false
                case 247: noSpaces = true
                case 246: noSpaces = false
                default: break
                }
                command = false
                continue
            }
            if signal {
                signal = false
                receive(0xFF)
            }
            receive(b)
        }
        return out
    }
}
