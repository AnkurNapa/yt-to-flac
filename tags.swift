// Artist tags for songs on the card, read cheaply: for FLAC only the comment block, skipping the cover.
import Foundation
import AVFoundation

enum Tags {
    private static var cache: [String: String] = [:]   // "path|size" to artist; the card scan runs on one queue at a time
    private static let lock = NSLock()

    /// The artist tag of a song, or "" when it has none. Remembered per file and size.
    static func artist(_ url: URL, size: Int) -> String {
        let key = url.path + "|\(size)"
        lock.lock(); let hit = cache[key]; lock.unlock()
        if let hit { return hit }
        let found = url.pathExtension.lowercased() == "flac" ? flacArtist(url) : avArtist(url)
        let value = found?.trimmingCharacters(in: .whitespaces) ?? ""
        lock.lock(); cache[key] = value; lock.unlock()
        return value
    }

    /// Walks the FLAC metadata blocks, reading only the VORBIS_COMMENT one.
    static func flacArtist(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard h.readData(ofLength: 4) == Data("fLaC".utf8) else { return nil }
        var offset: UInt64 = 4
        for _ in 0..<64 {
            let head = [UInt8](h.readData(ofLength: 4))
            guard head.count == 4 else { return nil }
            let last = head[0] & 0x80 != 0, type = head[0] & 0x7F
            let len = Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
            if type == 4 { return vorbisArtist(h.readData(ofLength: len)) }
            if last { return nil }
            offset += 4 + UInt64(len)
            do { try h.seek(toOffset: offset) } catch { return nil }
        }
        return nil
    }

    /// ARTIST from a Vorbis comment block; several ARTIST fields are joined with ", ".
    static func vorbisArtist(_ d: Data) -> String? {
        let b = [UInt8](d)
        func le32(_ i: Int) -> Int? {
            guard i + 4 <= b.count else { return nil }
            return Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
        }
        guard let vendor = le32(0), let count = le32(4 + vendor) else { return nil }
        var i = 8 + vendor
        var artists: [String] = []
        for _ in 0..<count {
            guard let n = le32(i), i + 4 + n <= b.count else { break }
            let field = String(decoding: b[(i + 4)..<(i + 4 + n)], as: UTF8.self)
            if let eq = field.firstIndex(of: "="), field[..<eq].uppercased() == "ARTIST" {
                artists.append(String(field[field.index(after: eq)...]))
            }
            i += 4 + n
        }
        return artists.isEmpty ? nil : artists.joined(separator: ", ")
    }

    static func avArtist(_ url: URL) -> String? {
        let sem = DispatchSemaphore(value: 0)
        var out: String?
        Task {
            let items = (try? await AVURLAsset(url: url).load(.commonMetadata)) ?? []
            let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtist).first
            out = try? await item?.load(.stringValue)
            sem.signal()
        }
        sem.wait()
        return out
    }

    /// The artists a song belongs under: "A.R. Rahman, Arijit Singh" gives both, "Zain Ali & Zohaib Ali" stays one act.
    static func artists(in tag: String) -> [String] {
        var s = tag
        for joiner in [" feat. ", " ft. ", " featuring ", " Feat. ", " Ft. ", ";", " / "] {
            s = s.replacingOccurrences(of: joiner, with: ", ")
        }
        let names = s.components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return names.isEmpty ? ["Unknown Artist"] : names
    }
}
