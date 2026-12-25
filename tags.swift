// Artist, album and length tags for songs on the card, read cheaply: for FLAC only the comment block, skipping the cover.
import Foundation
import AVFoundation

extension FileHandle {
    /// Up to n bytes, or none when the read fails. readData(ofLength:) would crash the app if the card were pulled out.
    func bytes(_ n: Int) -> Data { (try? read(upToCount: n)) ?? Data() }
}

struct TagInfo { var artist = "", album = "", track = 0, seconds = 0.0 }

enum Tags {
    private static var cache: [String: TagInfo] = [:]   // by "path|size"; the card scan runs on one queue at a time
    private static let lock = NSLock()

    /// Artist, album, track number and length of a song. Remembered per file and size.
    static func info(_ url: URL, size: Int) -> TagInfo {
        let key = url.path + "|\(size)"
        lock.lock(); let hit = cache[key]; lock.unlock()
        if let hit { return hit }
        let value = url.pathExtension.lowercased() == "flac" ? flacInfo(url) : avInfo(url)
        lock.lock(); cache[key] = value; lock.unlock()
        return value
    }

    /// Walks the FLAC metadata blocks, reading only STREAMINFO (the length) and VORBIS_COMMENT (the tags).
    static func flacInfo(_ url: URL) -> TagInfo {
        var out = TagInfo()
        guard let h = try? FileHandle(forReadingFrom: url) else { return out }
        defer { try? h.close() }
        guard h.bytes(4) == Data("fLaC".utf8) else { return out }
        var offset: UInt64 = 4
        for _ in 0..<64 {
            let head = [UInt8](h.bytes(4))
            guard head.count == 4 else { return out }
            let last = head[0] & 0x80 != 0, type = head[0] & 0x7F
            let len = Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
            if type == 0 { out.seconds = seconds(streamInfo: h.bytes(len)) }
            if type == 4 {
                let f = vorbisFields(h.bytes(len))
                out.artist = (f["ARTIST"] ?? []).joined(separator: ", ").trimmingCharacters(in: .whitespaces)
                out.album = f["ALBUM"]?.first?.trimmingCharacters(in: .whitespaces) ?? ""
                out.track = Int(f["TRACKNUMBER"]?.first?.split(separator: "/").first ?? "") ?? 0
                return out
            }
            if last { return out }
            offset += 4 + UInt64(len)
            do { try h.seek(toOffset: offset) } catch { return out }
        }
        return out
    }

    /// Length in seconds: a 20 bit sample rate, then after 8 other bits a 36 bit sample count.
    static func seconds(streamInfo d: Data) -> Double {
        let b = [UInt8](d).map(Int.init)
        guard b.count >= 18 else { return 0 }
        let rate = b[10] << 12 | b[11] << 4 | b[12] >> 4
        let samples = (b[13] & 0x0F) << 32 | b[14] << 24 | b[15] << 16 | b[16] << 8 | b[17]
        return rate > 0 ? Double(samples) / Double(rate) : 0
    }

    /// Every field of a Vorbis comment block, by upper case name.
    static func vorbisFields(_ d: Data) -> [String: [String]] {
        let b = [UInt8](d)
        func le32(_ i: Int) -> Int? {
            guard i + 4 <= b.count else { return nil }
            return Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
        }
        guard let vendor = le32(0), let count = le32(4 + vendor) else { return [:] }
        var i = 8 + vendor
        var fields: [String: [String]] = [:]
        for _ in 0..<count {
            guard let n = le32(i), i + 4 + n <= b.count else { break }
            let field = String(decoding: b[(i + 4)..<(i + 4 + n)], as: UTF8.self)
            if let eq = field.firstIndex(of: "=") {
                fields[field[..<eq].uppercased(), default: []].append(String(field[field.index(after: eq)...]))
            }
            i += 4 + n
        }
        return fields
    }

    static func avInfo(_ url: URL) -> TagInfo {
        let sem = DispatchSemaphore(value: 0)
        var out = TagInfo()
        Task {
            let asset = AVURLAsset(url: url)
            let items = (try? await asset.load(.commonMetadata)) ?? []
            func text(_ id: AVMetadataIdentifier) async -> String {
                let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first
                return ((try? await item?.load(.stringValue)) ?? "").trimmingCharacters(in: .whitespaces)
            }
            out.artist = await text(.commonIdentifierArtist)
            out.album = await text(.commonIdentifierAlbumName)
            let length = (try? await asset.load(.duration))?.seconds ?? 0
            out.seconds = length.isFinite ? length : 0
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
