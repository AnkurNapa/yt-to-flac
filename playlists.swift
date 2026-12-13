// Echo Mini playlists (the M3U files in Playlists/ on the card) and a small player for songs on the card.
import AppKit
import AVFoundation

extension Player {
    static func readPlaylists(_ root: URL) -> [Playlist] {
        playlists(root)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { url in
                let lines = M3U.read(url)
                return Playlist(id: url, name: url.deletingPathExtension().lastPathComponent,
                                entries: lines.filter(M3U.isEntry).map(M3U.normalise),
                                sample: lines.first(where: M3U.isEntry))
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

/// One queue, one song at a time. AVAudioPlayer plays FLAC, MP3, AAC, ALAC and WAV; Opus or APE files are skipped.
final class NowPlaying: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = NowPlaying()

    @Published private(set) var queue: [URL] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var problem = ""
    @Published private(set) var artwork: NSImage?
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
            a.play()
            audio = a
            duration = a.duration
            position = 0
            isPlaying = true
            problem = ""
            startTimer()
            loadArtwork(queue[i])
        } catch {
            problem = "Cannot play \(queue[i].lastPathComponent) on the Mac"
            load(i + 1, skipping: skipped + 1)
        }
    }

    func toggle() {
        guard let a = audio else { if !queue.isEmpty { load(index, skipping: 0) }; return }
        if a.isPlaying { a.pause(); isPlaying = false } else { a.play(); isPlaying = true }
    }

    func next() { index + 1 < queue.count ? load(index + 1, skipping: 0) : stop() }

    /// Back to the start of the song, or the song before when already near the start.
    func previous() {
        if let a = audio, a.currentTime > 3 { a.currentTime = 0; position = 0 } else if index > 0 { load(index - 1, skipping: 0) }
    }

    func seek(_ seconds: Double) {
        audio?.currentTime = seconds
        position = seconds
    }

    /// Lets go of the file too, so the card can be ejected or the song deleted.
    func stop() {
        audio?.stop()
        audio = nil
        timer?.invalidate()
        timer = nil
        isPlaying = false
        position = 0
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { next() }

    /// The cover embedded in the file, read off the main thread.
    private func loadArtwork(_ url: URL) {
        artwork = nil
        Task {
            let items = (try? await AVURLAsset(url: url).load(.commonMetadata)) ?? []
            let art = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first
            let data = try? await art?.load(.dataValue)
            let image = data.flatMap(NSImage.init(data:))
            await MainActor.run { if self.current == url { self.artwork = image } }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let a = self.audio else { return }
            self.position = a.currentTime
        }
    }
}

func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", s / 60, s % 60)
}
