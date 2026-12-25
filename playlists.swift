// Echo Mini playlists (the M3U files in Playlists/ on the card) and a small player for songs on the card.
import AppKit
import AVFoundation
import MediaPlayer
import os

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

    func remove(_ rows: [PlaylistRow], from list: Playlist) {
        change(list, "Removed from \(list.name)") { M3U.removing(entries: rows.map { ($0.number - 1, $0.rel) }, from: $0) }
    }

    /// False, with the reason in message, when the playlist could not be changed.
    @discardableResult
    func change(_ list: Playlist, _ done: String, _ edit: ([String]) -> [String]) -> Bool {
        defer { selectedRows = []; refresh() }
        do { try M3U.edit(list.id, edit); message = done; return true } catch {
            message = "Could not change \(list.name): \(error.localizedDescription)"
            return false
        }
    }

    /// Makes Playlists/<name>.m3u and selects it. Returns an error line, or nil when made.
    static func makePlaylist(_ name: String, root: URL) -> Result<URL, FirmwareError> {
        guard let clean = cleanName(name) else { return .failure(FirmwareError("Give the playlist a name.")) }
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

    func renamePlaylist(_ list: Playlist, to name: String) {
        guard let clean = Player.cleanName(name), clean != list.name else { return }
        M3U.lock.lock(); defer { M3U.lock.unlock() }
        let new = list.id.deletingLastPathComponent().appendingPathComponent(clean + "." + list.id.pathExtension)
        if FileManager.default.fileExists(atPath: new.path), clean.lowercased() != list.name.lowercased() {
            message = "There is already a playlist called \(clean)."
            return
        }
        do {
            try FileManager.default.moveItem(at: list.id, to: new)
            message = "Renamed to \(clean)"
            section = "list:" + new.path
        } catch { message = "Could not rename \(list.name): \(error.localizedDescription)" }
        refresh()
    }

    func deletePlaylist(_ list: Playlist) {
        M3U.lock.lock(); defer { M3U.lock.unlock() }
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
    @Published var isShuffled = UserDefaults.standard.bool(forKey: "shuffle") { didSet { UserDefaults.standard.set(isShuffled, forKey: "shuffle"); reorder() } }
    @Published var repeats = Repeat(rawValue: UserDefaults.standard.integer(forKey: "repeat")) ?? .off { didSet { UserDefaults.standard.set(repeats.rawValue, forKey: "repeat") } }
    @Published var volume = UserDefaults.standard.object(forKey: "volume") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(volume, forKey: "volume"); audio?.volume = Float(volume) }
    }
    enum Repeat: Int { case off, all, one }
    private var plain: [URL] = []   // the queue before shuffling
    private var hasKeys = false
    @Published private(set) var artwork: NSImage?
    private let clock = PlaybackClock.shared
    private var audio: AVAudioPlayer?
    private var timer: Timer?

    var current: URL? { queue.indices.contains(index) ? queue[index] : nil }
    var title: String { current?.deletingPathExtension().lastPathComponent ?? "" }
    var folder: String { current?.deletingLastPathComponent().lastPathComponent ?? "" }

    func play(_ songs: [URL], at start: Int) {
        plain = songs
        guard isShuffled, songs.indices.contains(start) else { queue = songs; load(start, skipping: 0); return }
        queue = NowPlaying.shuffled(songs, first: start)
        load(0, skipping: 0)
    }

    static func shuffled(_ songs: [URL], first: Int) -> [URL] {
        [songs[first]] + songs.enumerated().filter { $0.offset != first }.map(\.element).shuffled()
    }

    /// Shuffle was switched: the song playing now carries on and the rest changes order.
    private func reorder() {
        guard let song = current else { return }
        if isShuffled { queue = NowPlaying.shuffled(queue, first: index); index = 0 }
        else { queue = plain; index = plain.firstIndex(of: song) ?? 0 }
    }

    func playNext(_ songs: [URL]) {
        guard current != nil else { play(songs, at: 0); return }
        let at = (current.flatMap { plain.firstIndex(of: $0) } ?? plain.count - 1) + 1
        plain.insert(contentsOf: songs, at: at)
        queue.insert(contentsOf: songs, at: index + 1)
    }

    func jump(to i: Int) { load(i, skipping: 0) }

    /// Starts song i. A file that will not open is skipped, up to the whole queue once.
    private func load(_ i: Int, skipping skipped: Int) {
        guard queue.indices.contains(i), skipped < queue.count else { stop(); return }
        index = i
        do {
            let a = try AVAudioPlayer(contentsOf: queue[i])
            a.delegate = self
            a.volume = Float(volume)
            a.prepareToPlay()
            a.play()
            audio = a
            clock.duration = a.duration
            clock.position = 0
            isPlaying = true
            useMediaKeys()
            startTimer()
            loadArtwork(queue[i])
            readAhead(queue[i])
            if i + 1 < queue.count { readAhead(queue[i + 1]) }
        } catch {
            Player.shared.message = "Cannot play \(queue[i].lastPathComponent) on the Mac"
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
        tellSystem()
    }

    func next() {
        if index + 1 < queue.count { load(index + 1, skipping: 0) }
        else if repeats == .all { load(0, skipping: 0) }
        else { stop() }
    }

    /// Back to the start of the song, or the song before when already near the start.
    func previous() {
        if let a = audio, a.currentTime > 3 { a.currentTime = 0; clock.position = 0 } else if index > 0 { load(index - 1, skipping: 0) }
    }

    func seek(_ seconds: Double) {
        audio?.currentTime = seconds
        clock.position = seconds
        tellSystem()
    }

    /// Lets go of the file too, so the card can be ejected or the song deleted.
    func stop() {
        audio?.stop()
        audio = nil
        timer?.invalidate()
        timer = nil
        isPlaying = false
        clock.position = 0
        tellSystem()
    }

    // MARK: media keys and Control Centre

    /// Hooks up the keyboard's media keys, headphone buttons and Control Centre, once, when a song first plays.
    private func useMediaKeys() {
        defer { tellSystem() }
        guard !hasKeys else { return }
        hasKeys = true
        let c = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ act: @escaping () -> Void) {
            command.addTarget { _ in DispatchQueue.main.async(execute: act); return .success }
        }
        on(c.togglePlayPauseCommand) { self.toggle() }
        on(c.playCommand) { if !self.isPlaying { self.toggle() } }
        on(c.pauseCommand) { if self.isPlaying { self.toggle() } }
        on(c.nextTrackCommand) { self.next() }
        on(c.previousTrackCommand) { self.previous() }
        c.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            DispatchQueue.main.async { self.seek(e.positionTime) }
            return .success
        }
    }

    private func tellSystem() {
        guard hasKeys else { return }
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [MPMediaItemPropertyTitle: title, MPMediaItemPropertyPlaybackDuration: clock.duration,
                                   MPNowPlayingInfoPropertyElapsedPlaybackTime: audio?.currentTime ?? 0,
                                   MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0]
        if let art = artwork { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: art.size) { _ in art } }
        center.nowPlayingInfo = audio == nil ? nil : info
        center.playbackState = isPlaying ? .playing : (audio == nil ? .stopped : .paused)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if repeats == .one { load(index, skipping: 0) } else { next() }
    }

    private func loadArtwork(_ url: URL) {
        artwork = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let image = Artwork.image(for: url)
            DispatchQueue.main.async { if self.current == url { self.artwork = image; self.tellSystem() } }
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
            return flacPicture(h.bytes(16 << 20))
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

// MARK: - Drag and drop

extension Player {
    /// The card path of a file on the card ("05 Pop/Song.flac"), or nil when it lives elsewhere.
    static func cardPath(of url: URL, root: URL) -> String? {
        let base = root.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
    }

    /// Stops the copies queued so far. Songs dropped after this get a new flag, so they still copy.
    func stopCopying() {
        stopFlag.withLock { $0 = true }
        stopFlag = OSAllocatedUnfairLock(initialState: false)
        CopyStatus.shared.now = CopyProgress()
    }

    /// Queues songs for the card and keeps CopyStatus up to date. Each song joins the list as soon as it lands.
    func copy(_ groups: [(subfolder: String?, files: [String])], into folder: String, replace: Bool, finished: @escaping ([Sent]) -> Void) {
        let root = self.root, status = CopyStatus.shared, stop = stopFlag
        let files = groups.flatMap(\.files)
        var start = isCopying ? status.now : CopyProgress(folder: folder)
        start.songs += files.count
        start.total += files.reduce(0) { $0 + Int64((try? URL(fileURLWithPath: $1).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        status.now = start
        pendingCopies += 1
        Player.copyQueue.async {
            let sent = groups.map { group in
                Player.send(group.files, root: root, folder: folder, subfolder: group.subfolder, replace: replace,
                            isStopped: { stop.withLock { $0 } }) { name, added, done in
                    DispatchQueue.main.async {
                        status.now.folder = folder
                        status.now.name = name
                        status.now.bytes += added
                        if done { status.now.done += 1; self.refresh() }
                    }
                }
            }
            DispatchQueue.main.async {
                self.pendingCopies -= 1
                finished(sent)
                self.refresh()
            }
        }
    }

    /// Dropped files and folders as copy jobs: loose songs go straight in, a folder keeps its name and its own subfolders.
    static func dropGroups(_ urls: [URL]) -> [(subfolder: String?, files: [String])] {
        var loose: [String] = []
        var groups: [(subfolder: String?, files: [String])] = []
        for url in urls {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                for song in musicFiles(in: url) {
                    let sub = (url.lastPathComponent as NSString).appendingPathComponent((song.rel as NSString).deletingLastPathComponent)
                    if let i = groups.firstIndex(where: { $0.subfolder == sub }) { groups[i].files.append(song.url.path) }
                    else { groups.append((sub, [song.url.path])) }
                }
            } else if audio.contains(url.pathExtension.lowercased()) {
                loose.append(url.path)
            }
        }
        return (loose.isEmpty ? [] : [(nil, loose)]) + groups
    }

    /// Copies songs dropped from the Mac into a folder on the card, then into a playlist when one is given.
    func importFiles(_ urls: [URL], into folder: String, addTo list: Playlist? = nil) {
        let fromMac = urls.filter { Player.cardPath(of: $0, root: root) == nil }
        guard !fromMac.isEmpty else {
            message = "Those songs are already on the card. Right-click them to move them to another folder."
            return
        }
        let groups = Player.dropGroups(fromMac)
        guard !groups.isEmpty else { message = "Nothing to copy: drop music files or folders of music."; return }
        if list == nil { section = "folder:" + folder }   // show the folder, so the songs are seen arriving
        copy(groups, into: folder, replace: false) { sent in
            if let list {
                let sample = self.styleSample
                let added = self.change(list, "") { lines in sent.flatMap(\.rels).reduce(lines) { M3U.appending($1, to: $0, sample: sample) } }
                guard added else { self.message += " The songs are on the card in \(folder)."; return }
            }
            // Several groups that all went well read better as one line.
            let clean = sent.count > 1 && zip(sent, groups).allSatisfy { $0.rels.count == $1.files.count }
            self.message = clean ? "\(sent.reduce(0) { $0 + $1.rels.count }) tracks on the player in \(folder)"
                                 : sent.map(\.note).joined(separator: " · ")
        }
    }

    /// Drops songs already on the card at a place in a playlist. Used to reorder it too.
    func insert(_ urls: [URL], in list: Playlist, at index: Int) {
        let rels = urls.compactMap { Player.cardPath(of: $0, root: root) }
        let sample = styleSample
        guard !rels.isEmpty else { return }
        change(list, "Changed \(list.name)") { M3U.inserting(rels, at: index, in: $0, sample: sample) }
    }

    /// Adds songs that are already on the card to a playlist.
    func addDropped(_ urls: [URL], to list: Playlist) {
        let rels = urls.compactMap { Player.cardPath(of: $0, root: root) }
        guard !rels.isEmpty else { return }
        let sample = styleSample
        change(list, rels.count == 1 ? "Added to \(list.name)" : "Added \(rels.count) songs to \(list.name)") { lines in
            rels.reduce(lines) { M3U.appending($1, to: $0, sample: sample) }
        }
    }
}
