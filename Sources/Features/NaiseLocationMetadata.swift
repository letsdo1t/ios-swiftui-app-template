import Foundation

/// Blanks the place saved inside a camera video. Only the app's own copy is changed, and only
/// those few bytes: the picture, sound, colour, date and file size stay exactly the same.
/// Covers the standard MOV/MP4 location fields. A separate GPS telemetry track, as some action
/// cameras record, is not a location field and is left alone.
enum NaiseLocationMetadata {
    /// Number of location fields blanked. Safe to run again on the same file.
    @discardableResult
    static func remove(from url: URL) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var offset: UInt64 = 0
        var removed = 0
        while offset + 8 <= end {
            try handle.seek(toOffset: offset)
            guard let raw = try handle.read(upToCount: 16), raw.count >= 8 else { break }
            let head = [UInt8](raw)
            var size = UInt64(number(head, 0))
            if size == 1 {
                guard head.count == 16 else { break }
                size = UInt64(number(head, 8)) << 32 | UInt64(number(head, 12))
            } else if size == 0 {
                size = end - offset
            }
            guard size >= 8, size <= end - offset else { break }
            if type(head, 4) == "moov", size <= 128 * 1024 * 1024 {
                try handle.seek(toOffset: offset)
                guard let data = try handle.read(upToCount: Int(size)), data.count == Int(size) else { break }
                for change in changes(in: [UInt8](data)) {
                    try handle.seek(toOffset: offset + UInt64(change.offset))
                    try handle.write(contentsOf: Data(change.bytes))
                    if change.isField { removed += 1 }
                }
            }
            offset += size
        }
        if removed > 0 { try handle.synchronize() }
        return removed
    }

    struct Change { let offset: Int; let bytes: [UInt8]; let isField: Bool }

    static func changes(in moov: [UInt8]) -> [Change] {
        var result: [Change] = []
        let header = moov.count >= 8 && number(moov, 0) == 1 ? 16 : 8
        walk(moov, header, moov.count, depth: 0, &result)
        return result
    }

    private struct Atom { let start: Int; let body: Int; let end: Int; let code: UInt32; let name: String }

    private static let quickTimePlace: UInt32 = 0xA978_797A // "©xyz"

    private static func walk(_ b: [UInt8], _ from: Int, _ to: Int, depth: Int, _ out: inout [Change]) {
        guard depth < 8 else { return }
        for atom in atoms(b, from, to) {
            if atom.code == quickTimePlace || atom.name == "loci" {
                // "free" marks unused space, which every player skips.
                out.append(Change(offset: atom.start + 4, bytes: Array("free".utf8), isField: true))
                out.append(Change(offset: atom.body, bytes: [UInt8](repeating: 0, count: atom.end - atom.body), isField: false))
            } else if atom.name == "meta" {
                meta(b, atom, &out)
            } else if ["trak", "udta"].contains(atom.name) {
                walk(b, atom.body, atom.end, depth: depth + 1, &out)
            }
        }
    }

    private static func meta(_ b: [UInt8], _ atom: Atom, _ out: inout [Change]) {
        // MP4 puts four version bytes first. QuickTime does not.
        let start = type(b, atom.body + 4) == "hdlr" ? atom.body : atom.body + 4
        let children = atoms(b, start, atom.end)
        var places = Set<UInt32>()
        if let keys = children.first(where: { $0.name == "keys" }) {
            var position = keys.body + 8
            var index: UInt32 = 1
            while position + 8 <= keys.end {
                let size = Int(number(b, position))
                guard size >= 8, position + size <= keys.end else { break }
                let name = String(decoding: b[(position + 8)..<(position + size)], as: UTF8.self)
                if name.lowercased().contains("location") { places.insert(index) }
                position += size
                index += 1
            }
        }
        for list in children where list.name == "ilst" {
            for item in atoms(b, list.body, list.end) where places.contains(item.code) || item.code == quickTimePlace {
                for value in atoms(b, item.body, item.end) where value.name == "data" && value.end - value.body > 8 {
                    let isText = number(b, value.body) & 0xFF_FFFF == 1
                    let blank = [UInt8](repeating: isText ? 0x20 : 0, count: value.end - value.body - 8)
                    guard Array(b[(value.body + 8)..<value.end]) != blank else { continue }
                    out.append(Change(offset: value.body + 8, bytes: blank, isField: true))
                }
            }
        }
    }

    private static func atoms(_ b: [UInt8], _ from: Int, _ to: Int) -> [Atom] {
        var result: [Atom] = []
        var position = from
        while position >= 0, position + 8 <= to {
            let size = Int(number(b, position))
            guard size >= 8, size <= to - position else { break }
            result.append(Atom(start: position, body: position + 8, end: position + size,
                               code: number(b, position + 4), name: type(b, position + 4)))
            position += size
        }
        return result
    }

    private static func number(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= b.count else { return 0 }
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    private static func type(_ b: [UInt8], _ i: Int) -> String {
        guard i >= 0, i + 4 <= b.count else { return "" }
        return String(decoding: b[i..<(i + 4)], as: UTF8.self)
    }
}
