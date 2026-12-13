// Echo Mini playlists (the M3U files in Playlists/ on the card) and a small player for songs on the card.
import AppKit
import AVFoundation

extension Player {
    static func readPlaylists(_ root: URL) -> [Playlist] {
        playlists(root)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { url in
                let lines = M3U.read(url)
                let entries = lines.filter(M3U.isEntry).map(M3U.normalise)
                let missing = entries.filter { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
                return Playlist(id: url, name: url.deletingPathExtension().lastPathComponent,
                                entries: entries, sample: lines.first(where: M3U.isEntry), missing: Set(missing))
            }
    }

    /// Any raw entry line on the card, so a new playlist is written the way the others are.
    var styleSample: String? { playlists.lazy.compactMap(\.sample).first }

    func add(_ rel: String, to list: Playlist) {
        change(list, "Added to \(list.name)") { M3U.appending(rel, to: $0, sample: styleSample) }
    }

    func remove(_ rel: String, from list: Playlist) {
        change(list, "Removed from \(list.name)") { M3U.removing(rel, from: $0) }
    }

    private func change(_ list: Playlist, _ done: String, _ edit: ([String]) -> [String]) {
        do { try M3U.edit(list.id, edit); message = done } catch {
            message = "Could not change \(list.name): \(error.localizedDescription)"
        }
        refresh()
    }

    /// Makes Playlists/<name>.m3u and selects it. Returns an error line, or nil when made.
    static func makePlaylist(_ name: String, root: URL) -> Result<URL, FirmwareError> {
        let clean = name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined()
            .trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.hasPrefix(".") else { return .failure(FirmwareError("Give the playlist a name.")) }
        let dir = root.appendingPathComponent("Playlists")
        let url = dir.appendingPathComponent(clean + ".m3u")
        guard !FileManager.default.fileExists(atPath: url.path) else {
            return .failure(FirmwareError("There is already a playlist called \(clean)."))
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("#EXTM3U\n".utf8).write(to: url)
            return .success(url)
        } catch {
            return .failure(FirmwareError("Could not make the playlist: \(error.localizedDescription)"))
        }
    }

    /// Makes the playlist, selects it and returns it (empty), or nil with the reason in message.
    @discardableResult
    func newPlaylist(named name: String) -> Playlist? {
        defer { refresh() }
        switch Player.makePlaylist(name, root: root) {
        case .success(let url):
            let name = url.deletingPathExtension().lastPathComponent
            message = "Made \(name)"
            section = "list:" + url.path
            return Playlist(id: url, name: name, entries: [], sample: nil)
        case .failure(let e):
            message = e.text
            return nil
        }
    }

    func deletePlaylist(_ list: Playlist) {
        do { try FileManager.default.removeItem(at: list.id); message = "Deleted the playlist \(list.name)"; section = "all" } catch {
            message = "Could not delete \(list.name): \(error.localizedDescription)"
        }
        refresh()
    }

    /// A card path ("05 Pop/Song.flac") as a file URL.
    func url(for rel: String) -> URL { root.appendingPathComponent(rel) }
}

// MARK: - Playing songs from the card

/// Position and length of the song, ticking twice a second. Kept apart from NowPlaying so only the
/// now playing bar redraws on each tick, not the whole song table.
final class PlaybackClock: ObservableObject {
    static let shared = PlaybackClock()
    @Published var position: Double = 0
    @Published var duration: Double = 0
}

/// One queue, one song at a time. AVAudioPlayer plays FLAC, MP3, AAC, ALAC, WAV and Opus; others are skipped.
final class NowPlaying: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = NowPlaying()

    @Published private(set) var queue: [URL] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var problem = ""
    @Published private(set) var artwork: NSImage?
    private let clock = PlaybackClock.shared
    private var audio: AVAudioPlayer?
    private var timer: Timer?

    var current: URL? { queue.indices.contains(index) ? queue[index] : nil }
    var title: String { current?.deletingPathExtension().lastPathComponent ?? "" }
    var folder: String { current?.deletingLastPathComponent().lastPathComponent ?? "" }

    func play(_ songs: [URL], at start: Int) {
        queue = songs
        load(start, skipping: 0)
    }

    /// Starts song i. A file that will not open is skipped, up to the whole queue once.
    private func load(_ i: Int, skipping skipped: Int) {
        guard queue.indices.contains(i), skipped < queue.count else { stop(); return }
        index = i
        do {
            let a = try AVAudioPlayer(contentsOf: queue[i])
            a.delegate = self
            a.prepareToPlay()
            a.play()
            audio = a
            clock.duration = a.duration
            clock.position = 0
            isPlaying = true
            problem = ""
            startTimer()
            loadArtwork(queue[i])
            readAhead(queue[i])
            if i + 1 < queue.count { readAhead(queue[i + 1]) }
        } catch {
            problem = "Cannot play \(queue[i].lastPathComponent) on the Mac"
            load(i + 1, skipping: skipped + 1)
        }
    }

    /// Reads the whole file once in the background. macOS keeps it in memory, so playback never waits
    /// on the player's USB link, which stalls now and then and made the sound stutter.
    private func readAhead(_ url: URL) {
        DispatchQueue.global(qos: .utility).async {
            guard let h = try? FileHandle(forReadingFrom: url) else { return }
            defer { try? h.close() }
            while let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty {}
        }
    }

    func toggle() {
        guard let a = audio else { if !queue.isEmpty { load(index, skipping: 0) }; return }
        if a.isPlaying { a.pause(); isPlaying = false } else { a.play(); isPlaying = true }
    }

    func next() { index + 1 < queue.count ? load(index + 1, skipping: 0) : stop() }

    /// Back to the start of the song, or the song before when already near the start.
    func previous() {
        if let a = audio, a.currentTime > 3 { a.currentTime = 0; clock.position = 0 } else if index > 0 { load(index - 1, skipping: 0) }
    }

    func seek(_ seconds: Double) {
        audio?.currentTime = seconds
        clock.position = seconds
    }

    /// Lets go of the file too, so the card can be ejected or the song deleted.
    func stop() {
        audio?.stop()
        audio = nil
        timer?.invalidate()
        timer = nil
        isPlaying = false
        clock.position = 0
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { next() }

    private func loadArtwork(_ url: URL) {
        artwork = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let image = Artwork.image(for: url)
            DispatchQueue.main.async { if self.current == url { self.artwork = image } }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let a = self.audio else { return }
            self.clock.position = a.currentTime
        }
    }
}

// MARK: - Cover art

enum Artwork {
    /// The cover for a song: inside the file first, then a picture in its folder.
    static func image(for url: URL) -> NSImage? {
        if let data = embedded(url), let image = NSImage(data: data) { return image }
        let dir = url.deletingLastPathComponent()
        for name in ["cover.jpg", "folder.jpg", "cover.png", "folder.png", "front.jpg"] {
            if let image = NSImage(contentsOf: dir.appendingPathComponent(name)) { return image }
        }
        return nil
    }

    /// FLAC keeps its cover in a PICTURE block, which Apple's frameworks do not read; MP3 and M4A go through AVFoundation.
    static func embedded(_ url: URL) -> Data? {
        if url.pathExtension.lowercased() == "flac" {
            guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? h.close() }
            // Metadata blocks sit at the front; 16 MB covers even a large cover.
            return flacPicture(h.readData(ofLength: 16 << 20))
        }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        Task {
            let items = (try? await AVURLAsset(url: url).load(.commonMetadata)) ?? []
            let art = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first
            out = try? await art?.load(.dataValue)
            sem.signal()
        }
        sem.wait()
        return out
    }

    /// The image bytes of the first PICTURE block in a FLAC header, or nil.
    static func flacPicture(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count > 8, b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 else { return nil }   // "fLaC"
        func u32(_ i: Int) -> Int? {
            guard i + 4 <= b.count else { return nil }
            return Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
        }
        var i = 4
        while i + 4 <= b.count {
            let last = b[i] & 0x80 != 0, type = b[i] & 0x7F
            let len = Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
            let body = i + 4
            if type == 6 {   // PICTURE: type, mime, description, 4 sizes, then the image
                guard let mime = u32(body + 4) else { return nil }
                guard let desc = u32(body + 8 + mime) else { return nil }
                let sizeAt = body + 12 + mime + desc + 16
                guard let size = u32(sizeAt), sizeAt + 4 + size <= b.count else { return nil }
                return Data(b[(sizeAt + 4)..<(sizeAt + 4 + size)])
            }
            if last { return nil }
            i = body + len
        }
        return nil
    }
}

func timeText(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", s / 60, s % 60)
}
