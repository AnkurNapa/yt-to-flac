// The Snowsky Echo Mini side: send finished downloads to its SD card, browse and delete songs,
// install firmware, then clean the Mac helper files off and eject.
import SwiftUI
import AppKit
import os

// MARK: - Playlist files (pure, so the self test can check them)

enum M3U {
    /// "../01 Pop/a.flac", "/01 Pop/a.flac" and "01 Pop\a.flac" all become "01 Pop/a.flac".
    static func normalise(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/")
        while true {
            if s.hasPrefix("../") { s.removeFirst(3) }
            else if s.hasPrefix("./") { s.removeFirst(2) }
            else if s.hasPrefix("/") { s.removeFirst() }
            else { return s }
        }
    }

    static func isEntry(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && !t.hasPrefix("#")
    }

    static func same(_ line: String, _ rel: String) -> Bool {
        isEntry(line) && normalise(line).lowercased() == rel.lowercased()   // the card is FAT: case does not matter
    }

    /// Writes rel in the style the playlist already uses, so the player reads both alike.
    static func entry(_ rel: String, like lines: [String]) -> String {
        guard let sample = lines.first(where: isEntry) else { return "../" + rel }
        let s = sample.trimmingCharacters(in: .whitespaces)
        let prefix = s.hasPrefix("../") || s.hasPrefix("..\\") ? "../" : (s.hasPrefix("/") || s.hasPrefix("\\") ? "/" : "")
        let path = prefix + rel
        return s.contains("\\") ? path.replacingOccurrences(of: "/", with: "\\") : path
    }

    /// Newest first, under the #EXTM3U header. A song already listed moves to the top.
    static func adding(_ rel: String, to lines: [String]) -> [String] {
        var out = removing(rel, from: lines)
        out.insert(entry(rel, like: lines), at: out.first?.hasPrefix("#EXTM3U") == true ? 1 : 0)
        return out
    }

    /// Drops rel and the #EXTINF line in front of it.
    static func removing(_ rel: String, from lines: [String]) -> [String] {
        var out: [String] = []
        for line in lines {
            if same(line, rel) {
                if out.last?.hasPrefix("#EXTINF") == true { out.removeLast() }
                continue
            }
            out.append(line)
        }
        return out
    }

    /// Adds rel at the end, unless the playlist already has it. An empty playlist copies the style of sample.
    static func appending(_ rel: String, to lines: [String], sample: String? = nil) -> [String] {
        guard !lines.contains(where: { same($0, rel) }) else { return lines }
        let like = lines.contains(where: isEntry) ? lines : (sample.map { [$0] } ?? [])
        return lines + [entry(rel, like: like)]
    }

    /// A playlist as its header, its entries (each with the comment lines above it) and any trailing lines.
    static func split(_ lines: [String]) -> (head: [String], entries: [[String]], tail: [String]) {
        var head: [String] = [], entries: [[String]] = [], pending: [String] = []
        for line in lines {
            if line.hasPrefix("#EXTM3U") { head.append(line) }
            else if isEntry(line) { entries.append(pending + [line]); pending = [] }
            else { pending.append(line) }
        }
        return (head, entries, pending)
    }

    /// Puts rels in front of entry number `at`. One already listed moves there with its #EXTINF line.
    /// When a song is listed more than once, only the copy furthest from `at` moves, so none is lost.
    static func inserting(_ rels: [String], at: Int, in lines: [String], sample: String? = nil) -> [String] {
        let (head, entries, tail) = split(lines)
        let like = lines.contains(where: isEntry) ? lines : (sample.map { [$0] } ?? [])
        var taken = Set<Int>()
        let moved = rels.map { rel -> [String] in
            let found = entries.indices.filter { !taken.contains($0) && same(entries[$0].last ?? "", rel) }
            guard let i = found.max(by: { abs($0 - at) < abs($1 - at) }) else { return [entry(rel, like: like)] }
            taken.insert(i)
            return entries[i]
        }
        let kept = { (r: Range<Int>) in r.filter { !taken.contains($0) }.map { entries[$0] } }
        let cut = min(max(0, at), entries.count)
        return head + (kept(0..<cut) + moved + kept(cut..<entries.count)).flatMap { $0 } + tail
    }

    /// Drops single entries by place, so another copy of the same song stays. A place that no longer holds rel is left alone.
    static func removing(entries gone: [(place: Int, rel: String)], from lines: [String]) -> [String] {
        let (head, entries, tail) = split(lines)
        let left = entries.enumerated().filter { e in !gone.contains { $0.place == e.offset && same(e.element.last ?? "", $0.rel) } }
        return head + left.flatMap(\.element) + tail
    }

    /// Points a playlist at a song's new path, in the style of the old line.
    static func replacing(_ rel: String, with new: String, in lines: [String]) -> [String] {
        lines.map { same($0, rel) ? entry(new, like: [$0]) : $0 }
    }

    static func decode(_ data: Data) -> (lines: [String], bom: Bool, crlf: Bool) {
        var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let bom = text.hasPrefix("\u{FEFF}")
        if bom { text.removeFirst() }
        let crlf = text.contains("\r\n")
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return (lines, bom, crlf)
    }

    static func read(_ url: URL) -> [String] { (try? Data(contentsOf: url)).map { decode($0).lines } ?? [] }

    /// Held for every playlist change: copies, moves and deletes edit them off the main thread.
    static let lock = NSRecursiveLock()

    /// Reads, changes and writes a playlist, keeping its line endings and byte order mark.
    static func edit(_ url: URL, _ change: ([String]) -> [String]) throws {
        lock.lock(); defer { lock.unlock() }
        let (lines, bom, crlf) = decode(try Data(contentsOf: url))
        let new = change(lines)
        guard new != lines else { return }
        let nl = crlf ? "\r\n" : "\n"
        try Data(((bom ? "\u{FEFF}" : "") + new.joined(separator: nl) + nl).utf8).write(to: url, options: .atomic)
    }
}

// MARK: - Firmware rules

enum Firmware: Equatable {
    case eightGB, mini   // HIFIECxx.IMG for the 8 GB player, MINIVxx.IMG for the 512 MB one

    init?(fileName: String) {
        let n = fileName.uppercased()
        guard n.hasSuffix(".IMG") else { return nil }
        if n.hasPrefix("HIFIEC") { self = .eightGB } else if n.hasPrefix("MINIV") { self = .mini } else { return nil }
    }

    /// A problem with putting this file on a drive of this size, or nil when it fits.
    static func problem(fileName: String, driveBytes: Int64) -> String? {
        guard let kind = Firmware(fileName: fileName) else {
            return "\(fileName) is not Echo Mini firmware. It must be named HIFIECxx.IMG or MINIVxx.IMG."
        }
        let small = driveBytes > 0 && driveBytes < 2_000_000_000
        if kind == .eightGB && small { return "This drive looks like the 512 MB player. It needs a MINIVxx.IMG file." }
        if kind == .mini && !small { return "This drive looks like the 8 GB player. It needs a HIFIECxx.IMG file." }
        return nil
    }
}

// MARK: - Newest firmware from FiiO

enum FirmwareSource {
    /// FiiO's forum thread that lists every Echo Mini firmware zip.
    static let page = "https://forum.fiio.com/note/showNoteContent.do?id=202501210934383987154"
    static let host = "https://fiio-firmware.fiio.net/"

    /// The highest version zip linked from the page. 512M only zips are skipped: newer zips carry both images.
    static func newest(in html: String) -> (version: [Int], url: String)? {
        let re = try! NSRegularExpression(pattern: #"https://fiio-firmware\.fiio\.net/[^"'\s<>]+\.zip"#)
        var best: (version: [Int], url: String)?
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(m.range, in: html) else { continue }
            let link = String(html[range])
            let name = (link.removingPercentEncoding ?? link).uppercased()
            guard !name.contains("512M"),
                  let v = name.range(of: #"V\d+(\.\d+)+"#, options: .regularExpression) else { continue }
            let version = name[v].dropFirst().split(separator: ".").compactMap { Int($0) }
            if best == nil || best!.version.lexicographicallyPrecedes(version) { best = (version, link) }
        }
        return best
    }

    static func label(_ v: [Int]) -> String { "V" + v.map(String.init).joined(separator: ".") }

    /// Downloads and unzips the newest firmware into ~/Downloads, then returns its IMG for this player size.
    static func download(wantMini: Bool) -> Result<(version: String, image: URL), FirmwareError> {
        let fm = FileManager.default
        let page = Player.run("/usr/bin/curl", ["-sfL", "--max-time", "30", "-A", "Mozilla/5.0", FirmwareSource.page])
        guard page.code == 0, let found = newest(in: page.out), found.url.hasPrefix(host) else {
            return .failure(FirmwareError("Could not read FiiO's firmware page. Download the zip by hand and choose the IMG file."))
        }
        let version = label(found.version)
        let dir = URL(fileURLWithPath: NSHomeDirectory() + "/Downloads/echo-mini-fw-" + version.lowercased())
        let zip = dir.appendingPathComponent("firmware.zip")
        let out = dir.appendingPathComponent("unzipped")
        try? fm.removeItem(at: out)   // only the parts this app writes
        do { try fm.createDirectory(at: out, withIntermediateDirectories: true) } catch {
            return .failure(FirmwareError("Could not make \(dir.path): \(error.localizedDescription)"))
        }
        let get = Player.run("/usr/bin/curl", ["-sfL", "--max-time", "300", "-A", "Mozilla/5.0", "-o", zip.path, found.url])
        guard get.code == 0 else { return .failure(FirmwareError("The firmware download failed. Check the internet connection and try again.")) }
        guard Player.run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path]).code == 0 else {
            return .failure(FirmwareError("The firmware zip would not open. Try again, or download it by hand."))
        }
        let prefix = wantMini ? "MINIV" : "HIFIEC"
        let walk = fm.enumerator(at: out, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        while let f = walk?.nextObject() as? URL {
            let n = f.lastPathComponent.uppercased()
            if n.hasPrefix(prefix) && n.hasSuffix(".IMG") { return .success((version, f)) }
        }
        return .failure(FirmwareError("\(version) has no \(prefix)xx.IMG file for this player."))
    }
}

struct FirmwareError: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

// MARK: - The player

struct Song: Identifiable { let id: URL; let name: String; let bytes: Int64; var tags = TagInfo(); var added = Date.distantPast }
struct PlayerFolder: Identifiable {
    let id: URL; let name: String; let songs: [Song]
    var isRoot = false   // songs lying loose on the card, outside any folder
    func rel(_ song: Song) -> String { isRoot ? song.name : name + "/" + song.name }
}
/// What one copy did: a line to show, plus the card paths of the songs now there.
struct Sent { let note: String; let rels: [String] }
struct PendingDelete { let song: Song; let folder: PlayerFolder }
/// Every copy now queued or running, added together, for the progress bar.
struct CopyProgress {
    var folder = "", name = "", songs = 0, done = 0, bytes: Int64 = 0, total: Int64 = 0
    var fraction: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : 0 }
}
/// Kept apart from Player so only the copy bar redraws as bytes arrive, not the whole song table.
final class CopyStatus: ObservableObject {
    static let shared = CopyStatus()
    @Published var now = CopyProgress()
}
/// What the last song table was made from, so it is sorted again only when one of these changes.
struct RowKey: Equatable { let scan: Int; let folders: [URL]; let search: String; let sort: [KeyPathComparator<SongItem>] }
struct Drive: Identifiable, Hashable { let id: String; let name: String; let bytes: Int64 }
/// An M3U file in Playlists/. entries are card paths such as "05 Pop/Song.flac"; sample is one raw line, for style.
struct Playlist: Identifiable, Hashable {
    let id: URL; let name: String; let entries: [String]; let sample: String?
    var missing: Set<String> = []   // entries with no file on the card, found when the card is read
}

final class Player: ObservableObject {
    static let shared = Player()
    static let audio: Set<String> = ["flac", "mp3", "m4a", "aac", "wav", "ogg", "opus", "ape", "wma", "aif", "aiff", "dsf"]

    /// Where the music card mounts. The Echo Mini's card shows as Untitled unless renamed.
    @Published var path: String { didSet { UserDefaults.standard.set(path, forKey: "playerPath"); refresh() } }
    /// Genre folder new downloads are copied into; empty means do not copy.
    @Published var sendTo: String { didSet { UserDefaults.standard.set(sendTo, forKey: "playerFolder") } }
    @Published private(set) var isMounted = false
    @Published private(set) var folders: [PlayerFolder] = [] { didSet { scanCount += 1 } }
    @Published private(set) var loose: PlayerFolder?   // songs outside any folder, nil when there are none
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var drives: [Drive] = []   // every ejectable drive, for firmware
    @Published private(set) var playlists: [Playlist] = []
    @Published var selectedRows = Set<Int>()   // places chosen in the open playlist
    @Published var section: String? = "all" { didSet { selectedRows = [] } }   // sidebar choice: all, folder:<name>, list:<path>, firmware
    @Published var pendingPlaylistDelete: Playlist?
    @Published var message = ""
    @Published var busy = false
    @Published private(set) var isCopying = false
    var stopFlag = OSAllocatedUnfairLock(initialState: false)   // shared by the copies queued so far
    private(set) var scanCount = 0
    var rowCache: (key: RowKey, rows: [SongItem])?
    var pendingCopies = 0 { didSet { if isCopying != (pendingCopies > 0) { isCopying = pendingCopies > 0 } } }
    static let copyQueue = DispatchQueue(label: "yt2flac.copy", qos: .userInitiated)   // one copy at a time
    private var isScanning = false, scanAgain = false
    private var watcher: FSEventStreamRef?, watched = ""
    @Published var pendingDelete: [PendingDelete] = []   // waiting for the user to confirm
    @Published var search = ""
    @Published var artist: String?   // chosen in the Artists view
    @Published var album: String?   // chosen in the Albums view
    @Published var selectedSongs = Set<URL>()
    static let titleOrder = [KeyPathComparator(\SongItem.title)]
    @Published var songSort = Player.titleOrder
    @Published var firmwareFile: URL?
    @Published var firmwareDrive = ""
    @Published var newestFirmware = ""   // "V5.0.0" once fetched

    private init() {
        path = UserDefaults.standard.string(forKey: "playerPath") ?? "/Volumes/Untitled"
        sendTo = UserDefaults.standard.string(forKey: "playerFolder") ?? ""
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        }
        refresh()
    }

    var root: URL { URL(fileURLWithPath: path) }
    var allFolders: [PlayerFolder] { folders + (loose.map { [$0] } ?? []) }
    var musicBytes: Int64 { allFolders.reduce(0) { $0 + $1.songs.reduce(0) { $0 + $1.bytes } } }

    /// Fetches the newest firmware from FiiO and picks the file that suits the connected player.
    func fetchNewestFirmware() {
        let size = drives.first { $0.id == firmwareDrive }?.bytes ?? 0
        let wantMini = size > 0 && size < 2_000_000_000
        busy = true
        message = "Looking for the newest firmware on FiiO's site..."
        DispatchQueue.global(qos: .userInitiated).async {
            let result = FirmwareSource.download(wantMini: wantMini)
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let got):
                    self.newestFirmware = got.version
                    self.firmwareFile = got.image
                    self.message = "Firmware \(got.version) downloaded to ~/Downloads. Ready to install."
                case .failure(let e):
                    self.message = e.text
                }
            }
        }
    }
    var sendFolder: String? { isMounted && folders.contains { $0.name == sendTo } ? sendTo : nil }

    /// Rereads the card. A call during a scan runs one more afterwards, so an old scan never hides a new song.
    func refresh() {
        guard !isScanning else { scanAgain = true; return }
        isScanning = true
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async {
            let scan = Player.scan(root)
            let lists = scan == nil ? [] : Player.readPlaylists(root)
            let drives = Player.ejectableDrives()
            DispatchQueue.main.async {
                self.isScanning = false
                defer { if self.scanAgain { self.scanAgain = false; self.refresh() } }
                guard self.root == root else { return }
                self.isMounted = scan != nil
                self.watch(scan == nil ? "" : root.path)
                self.loose = scan.flatMap { $0.loose.songs.isEmpty ? nil : $0.loose }
                self.folders = scan?.folders ?? []
                self.playlists = lists
                self.freeBytes = scan?.free ?? 0
                self.totalBytes = scan?.total ?? 0
                self.drives = drives.filter { $0.id != root.path }
                if !self.drives.contains(where: { $0.id == self.firmwareDrive }) { self.firmwareDrive = self.drives.first?.id ?? "" }
            }
        }
    }

    /// Rereads the card whenever anything on it changes, Finder copies included. An empty path stops watching.
    private func watch(_ card: String) {
        guard card != watched else { return }
        if let old = watcher { FSEventStreamStop(old); FSEventStreamInvalidate(old); FSEventStreamRelease(old); watcher = nil }
        watched = card
        guard !card.isEmpty else { return }
        let changed: FSEventStreamCallback = { _, _, _, _, _, _ in Player.shared.refresh() }
        guard let stream = FSEventStreamCreate(nil, changed, nil, [card] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               1, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        watcher = stream
    }

    // MARK: reading the card

    static func scan(_ root: URL) -> (folders: [PlayerFolder], loose: PlayerFolder, free: Int64, total: Int64)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
              let names = try? fm.contentsOfDirectory(atPath: root.path) else { return nil }
        let folders = names
            .filter { !$0.hasPrefix(".") && $0 != "Playlists" && $0 != "System Volume Information" }
            .map { root.appendingPathComponent($0) }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { PlayerFolder(id: $0, name: $0.lastPathComponent, songs: songs(in: $0)) }
        let vals = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        let loose = names.filter { !$0.hasPrefix(".") && audio.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { song(root.appendingPathComponent($0), name: $0) }
        return (folders, PlayerFolder(id: root, name: "Loose Songs", songs: loose, isRoot: true), Int64(vals?.volumeAvailableCapacity ?? 0), Int64(vals?.volumeTotalCapacity ?? 0))
    }

    static func song(_ url: URL, name: String) -> Song {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
        let size = v?.fileSize ?? 0
        return Song(id: url, name: name, bytes: Int64(size), tags: Tags.info(url, size: size), added: v?.creationDate ?? .distantPast)
    }

    static func songs(in dir: URL) -> [Song] { musicFiles(in: dir).map { song($0.url, name: $0.rel) } }

    /// Music files under dir, with their path inside it, in name order. Reads no tags, so it is quick.
    static func musicFiles(in dir: URL) -> [(url: URL, rel: String)] {
        guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
                                                        options: [.skipsHiddenFiles]) else { return [] }
        let depth = dir.resolvingSymlinksInPath().pathComponents.count   // the walk may hand back resolved paths
        var out: [(url: URL, rel: String)] = []
        for case let url as URL in walk where audio.contains(url.pathExtension.lowercased()) {
            out.append((url, url.resolvingSymlinksInPath().pathComponents.dropFirst(depth).joined(separator: "/")))
        }
        return out.sorted { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending }
    }

    static func playlists(_ root: URL) -> [URL] {
        let dir = root.appendingPathComponent("Playlists")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && ["m3u", "m3u8"].contains(($0 as NSString).pathExtension.lowercased()) }
            .map { dir.appendingPathComponent($0) }
    }

    static func ejectableDrives() -> [Drive] {
        let keys: [URLResourceKey] = [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeNameKey, .volumeTotalCapacityKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)),
                  v.volumeIsEjectable == true || v.volumeIsRemovable == true else { return nil }
            return Drive(id: url.path, name: v.volumeName ?? url.lastPathComponent, bytes: Int64(v.volumeTotalCapacity ?? 0))
        }
    }

    // MARK: changing the card

    /// Copies songs into a folder on the card and puts them at the top of Recently Added. Runs on copyQueue.
    /// replace: a song of the same name is replaced (a repeat download); otherwise both are kept.
    /// onProgress gets the song, the bytes just written and whether that song is now finished.
    static func send(_ files: [String], root: URL, folder: String, subfolder: String?, replace: Bool = true,
                     isStopped: () -> Bool = { false }, onProgress: (String, Int64, Bool) -> Void = { _, _, _ in }) -> Sent {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return Sent(note: "Player not plugged in, not copied", rels: []) }
        var dir = root.appendingPathComponent(folder)
        var rel = folder
        if let sub = subfolder, !sub.isEmpty { dir.appendPathComponent(sub); rel += "/" + sub }
        // shortcut: checked once per batch, enough for a card in the user's hand; use openat if others can write to it live
        var step = root
        for part in rel.split(separator: "/") {
            step.appendPathComponent(String(part))
            if part == ".." || (try? fm.attributesOfItem(atPath: step.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
                return Sent(note: "Not copied: \(part) on the card is a link to another place", rels: [])
            }
        }
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            return Sent(note: "Could not copy to the player: \(error.localizedDescription)", rels: [])
        }
        var copied: [String] = [], already: [String] = [], failed: [String] = []
        for f in files where !isStopped() {
            let src = URL(fileURLWithPath: f), name = src.lastPathComponent
            var dest = dir.appendingPathComponent(name)
            let size = Int64((try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            // "Song.flac" taken by a different song becomes "Song 2.flac", or the next free number.
            var n = 1, isThere = false
            while !replace, !isThere, fm.fileExists(atPath: dest.path) {
                isThere = sameSong(src, dest)
                if !isThere { n += 1; dest = dir.appendingPathComponent("\(src.deletingPathExtension().lastPathComponent) \(n).\(src.pathExtension)") }
            }
            if isThere {
                already.append(rel + "/" + dest.lastPathComponent)
                onProgress(name, size, true)
                continue
            }
            let part = dir.appendingPathComponent(".copying")   // hidden, so a half-copied song is never listed
            do {
                let room = try? URL(fileURLWithPath: root.path).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
                if let room, size > Int64(room) { throw FirmwareError("not enough space on the card") }
                try copyBytes(src, to: part) {
                    if isStopped() { throw CancellationError() }
                    onProgress(name, $0, false)
                }
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: part, to: dest)
                copied.append(rel + "/" + dest.lastPathComponent)
                onProgress(name, 0, true)
            } catch {
                try? fm.removeItem(at: part)
                if error is CancellationError { break }
                failed.append("\(name): \((error as? FirmwareError)?.text ?? error.localizedDescription)")
                guard fm.fileExists(atPath: root.path) else { break }   // unplugged: the rest would fail too
            }
        }
        if !copied.isEmpty, let recent = playlists(root).first(where: { $0.lastPathComponent.lowercased().contains("recently added") }) {
            try? M3U.edit(recent) { lines in copied.reversed().reduce(lines) { M3U.adding($1, to: $0) } }
        }
        return Sent(note: note(folder, files.count, copied.count, already.count, failed, stopped: isStopped()), rels: copied + already)
    }

    static func note(_ folder: String, _ all: Int, _ copied: Int, _ already: Int, _ failed: [String], stopped: Bool) -> String {
        if stopped && copied + already < all { return "Stopped. Copied \(copied) of \(all) to \(folder)" }
        if !failed.isEmpty {
            let more = failed.count > 2 ? "; \(failed.count - 2) more" : ""
            return "Copied \(copied) of \(all) to \(folder). Could not copy " + failed.prefix(2).joined(separator: "; ") + more
        }
        if all == 1 { return already == 1 ? "Already on the player in \(folder)" : "On the player in \(folder)" }
        return "\(copied) tracks on the player in \(folder)" + (already > 0 ? " · \(already) already there" : "")
    }

    /// Renames or moves a song on the card. Every playlist follows it.
    static func relocate(_ rel: String, to new: String, root: URL) throws {
        let fm = FileManager.default
        let from = root.appendingPathComponent(rel), to = root.appendingPathComponent(new)
        guard rel != new else { return }
        if fm.fileExists(atPath: to.path), rel.lowercased() != new.lowercased() {
            throw FirmwareError("There is already a \(to.lastPathComponent) in that folder.")
        }
        try fm.moveItem(at: from, to: to)
        for list in playlists(root) { try? M3U.edit(list) { M3U.replacing(rel, with: new, in: $0) } }
    }

    /// Moves songs into another folder, or renames one when name is given. Waits its turn behind any copy.
    func relocate(_ rows: [SongItem], folder: String? = nil, name: String? = nil) {
        let root = self.root
        let jobs = rows.map { row -> (String, String) in
            let dir = folder ?? (row.rel as NSString).deletingLastPathComponent
            let file = name.map { $0 + "." + row.id.pathExtension } ?? row.id.lastPathComponent
            return (row.rel, dir.isEmpty ? file : dir + "/" + file)
        }
        Player.copyQueue.async {
            var failed: [String] = []
            for (old, new) in jobs {
                do { try Player.relocate(old, to: new, root: root) } catch {
                    failed.append((error as? FirmwareError)?.text ?? error.localizedDescription)
                }
            }
            DispatchQueue.main.async {
                let done = name != nil ? "Renamed" : "Moved \(jobs.count == 1 ? "1 song" : "\(jobs.count) songs") to \(folder ?? "")"
                self.message = failed.first ?? done
                self.selectedSongs = []
                self.refresh()
            }
        }
    }

    /// A name FAT cards accept, or nil when nothing usable is left.
    static func cleanName(_ name: String) -> String? {
        let clean = name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined().trimmingCharacters(in: .whitespaces)
        return clean.isEmpty || clean.hasPrefix(".") ? nil : clean
    }

    func newFolder(named name: String) {
        guard let clean = Player.cleanName(name) else { message = "Give the folder a name."; return }
        let dir = root.appendingPathComponent(clean)
        guard !FileManager.default.fileExists(atPath: dir.path) else { message = "There is already a folder called \(clean)."; return }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            message = "Made \(clean)"
            section = "folder:" + clean
        } catch { message = "Could not make the folder: \(error.localizedDescription)" }
        refresh()
    }

    /// Same size, first megabyte and last megabyte. FileManager's contentsEqual reads in 8 KB pieces, which takes
    /// minutes a song over the player's USB link.
    /// shortcut: the middle is not read, compare it all if two versions of a song ever differ only there
    static func sameSong(_ a: URL, _ b: URL) -> Bool {
        func size(_ u: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.intValue }
        guard let n = size(a), n == size(b), let x = try? FileHandle(forReadingFrom: a), let y = try? FileHandle(forReadingFrom: b) else { return false }
        defer { try? x.close(); try? y.close() }
        for at in Set([0, max(0, n - (1 << 20))]) {
            guard (try? x.seek(toOffset: UInt64(at))) != nil, (try? y.seek(toOffset: UInt64(at))) != nil,
                  let p = try? x.read(upToCount: 1 << 20) ?? Data(), let q = try? y.read(upToCount: 1 << 20) ?? Data(), p == q else { return false }
        }
        return true
    }

    /// Copies in 1 MB steps, reporting each. Skips the Mac's write cache, so progress is what the card really holds.
    static func copyBytes(_ src: URL, to dest: URL, onBytes: (Int64) throws -> Void) throws {
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }
        // Always a new file: a link planted on the card must not lead the write to a file elsewhere on the Mac.
        try? FileManager.default.removeItem(at: dest)
        let fd = open(dest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        _ = fcntl(output.fileDescriptor, F_NOCACHE, 1)
        while try autoreleasepool(invoking: {
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
            try output.write(contentsOf: chunk)
            try onBytes(Int64(chunk.count))
            return true
        }) {}
        try output.synchronize()
    }

    /// Deletes a song and takes it out of every playlist.
    static func delete(_ song: URL, rel: String, root: URL) throws {
        let fm = FileManager.default
        try fm.removeItem(at: song)
        try? fm.removeItem(at: song.deletingLastPathComponent().appendingPathComponent("._" + song.lastPathComponent))
        for list in playlists(root) { try? M3U.edit(list) { M3U.removing(rel, from: $0) } }
    }

    func delete(_ items: [PendingDelete]) {
        let root = self.root
        message = "Deleting..."
        Player.copyQueue.async {
            var failed: [String] = []
            for p in items {
                do { try Player.delete(p.song.id, rel: p.folder.rel(p.song), root: root) } catch {
                    failed.append("\(p.song.name): \(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async {
                self.message = failed.isEmpty ? (items.count == 1 ? "Deleted \(items[0].song.name)" : "Deleted \(items.count) songs")
                                              : "Could not delete " + failed.joined(separator: "; ")
                self.selectedSongs = []
                self.refresh()
            }
        }
    }

    /// Removes the ._ files macOS leaves on FAT cards, then ejects. Only ever runs on a drive under /Volumes.
    static func cleanAndEject(_ drive: String) -> (ok: Bool, removed: Int, detail: String) {
        guard drive.hasPrefix("/Volumes/"), drive.count > "/Volumes/".count else { return (false, 0, "Not a removable drive") }
        let found = run("/usr/bin/find", [drive, "-name", "._*", "-type", "f", "-print", "-delete"])
        _ = run("/usr/sbin/dot_clean", ["-m", drive])
        let ej = run("/usr/sbin/diskutil", ["eject", drive])
        return (ej.code == 0, found.out.split(separator: "\n").count, ej.out)
    }

    func cleanAndEjectCard() {
        let drive = path
        busy = true
        message = "Cleaning and ejecting..."
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Player.cleanAndEject(drive)
            DispatchQueue.main.async {
                self.busy = false
                self.message = r.ok ? "Removed \(r.removed) Mac helper files and ejected. Safe to unplug."
                                     : "Could not eject: \(r.detail)"
                self.refresh()
            }
        }
    }

    /// Copies the firmware to the player's internal memory, cleans it and ejects.
    func installFirmware() {
        guard let file = firmwareFile, let drive = drives.first(where: { $0.id == firmwareDrive }) else { return }
        if isMounted { message = "Take the SD card out of the player first. It must be out for the update."; return }
        if let problem = Firmware.problem(fileName: file.lastPathComponent, driveBytes: drive.bytes) { message = problem; return }
        busy = true
        message = "Copying \(file.lastPathComponent) to \(drive.name)..."
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            let dest = URL(fileURLWithPath: drive.id).appendingPathComponent(file.lastPathComponent.uppercased())
            var text: String
            do {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: file, to: dest)
                let a = try fm.attributesOfItem(atPath: file.path)[.size] as? Int64
                let b = try fm.attributesOfItem(atPath: dest.path)[.size] as? Int64
                guard a == b else { throw CocoaError(.fileWriteUnknown) }
                let r = Player.cleanAndEject(drive.id)
                text = r.ok ? "Firmware copied and the player ejected. Unplug it, then switch it off and on: it updates by itself. Keep it charged until it finishes."
                            : "Firmware copied, but the eject failed: \(r.detail). Eject it from Finder before unplugging."
            } catch {
                try? fm.removeItem(at: dest)
                text = "Could not copy the firmware: \(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                self.busy = false
                self.message = text
                self.refresh()
            }
        }
    }

    static func run(_ tool: String, _ args: [String]) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

/// Run from --selftest: playlist edits, firmware rules, then copy and delete on a fake card.
func playerSelfTest() {
    precondition(M3U.normalise("..\\01 Pop\\a.flac") == "01 Pop/a.flac")
    let list = ["#EXTM3U", "#EXTINF:1,Old", "../01 Pop/old.flac"]
    precondition(M3U.adding("02 Rock/new.flac", to: list) == ["#EXTM3U", "../02 Rock/new.flac", "#EXTINF:1,Old", "../01 Pop/old.flac"])
    precondition(M3U.removing("01 pop/OLD.flac", from: list) == ["#EXTM3U"])
    precondition(M3U.entry("a/b.mp3", like: ["/x/y.mp3"]) == "/a/b.mp3" && M3U.entry("a/b.mp3", like: []) == "../a/b.mp3")
    precondition(M3U.adding("01 Pop/old.flac", to: list).filter(M3U.isEntry) == ["../01 Pop/old.flac"])

    precondition(Firmware(fileName: "HIFIEC50.IMG") == .eightGB && Firmware(fileName: "miniv500.img") == .mini)
    precondition(Firmware(fileName: "notes.txt") == nil)
    precondition(Firmware.problem(fileName: "HIFIEC50.IMG", driveBytes: 7_800_000_000) == nil)
    precondition(Firmware.problem(fileName: "HIFIEC50.IMG", driveBytes: 500_000_000) != nil)
    precondition(Firmware.problem(fileName: "MINIV500.IMG", driveBytes: 7_800_000_000) != nil)

    let page = #"<a href="https://fiio-firmware.fiio.net/ECHO%20MINI/ECHO%20MINI%20V3.9.0.zip">a</a> "#
        + #"<a href="https://fiio-firmware.fiio.net/ECHO%20MINI/ECHO%20MINI%20V5.0.0.zip">b</a> "#
        + #"<a href="https://fiio-firmware.fiio.net/ECHO%20MINI/ECHO%20MINI%20V9.7%20512M.zip">c</a> "#
        + #"<a href="https://fiio-firmware.fiio.net/EN/ECHO%20MINI%20V1.4.6.zip">d</a>"#
    let newest = FirmwareSource.newest(in: page)!
    precondition(newest.version == [5, 0, 0] && newest.url.hasSuffix("V5.0.0.zip"))
    precondition(FirmwareSource.label([5, 0, 0]) == "V5.0.0" && FirmwareSource.newest(in: "nothing") == nil)

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("yt2flac-card-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    try! fm.createDirectory(at: root.appendingPathComponent("01 Pop"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: root.appendingPathComponent("Playlists"), withIntermediateDirectories: true)
    let recent = root.appendingPathComponent("Playlists/Recently Added.m3u")
    try! Data("#EXTM3U\r\n../01 Pop/old.flac\r\n".utf8).write(to: recent)
    let src = root.appendingPathComponent("a.flac")
    try! Data("x".utf8).write(to: src)

    let outside = root.appendingPathComponent("outside.txt")
    try! Data("keep".utf8).write(to: outside)
    try! fm.createSymbolicLink(at: root.appendingPathComponent("01 Pop/.copying"), withDestinationURL: outside)
    var sent: Int64 = 0, finished = 0
    for _ in 0..<2 {   // the second copy replaces the first
        let note = Player.send([src.path], root: root, folder: "01 Pop", subfolder: nil, onProgress: { sent += $1; finished += $2 ? 1 : 0 }).note
        precondition(note == "On the player in 01 Pop")
    }
    precondition(sent == 2 && finished == 2)
    precondition(try! Data(contentsOf: outside) == Data("keep".utf8))   // the planted link was not followed
    precondition(try! Data(contentsOf: root.appendingPathComponent("01 Pop/a.flac")) == Data("x".utf8))
    precondition(!fm.fileExists(atPath: root.appendingPathComponent("01 Pop/.copying").path))
    precondition(try! String(contentsOf: recent, encoding: .utf8) == "#EXTM3U\r\n../01 Pop/a.flac\r\n../01 Pop/old.flac\r\n")
    let away = root.appendingPathComponent("Playlists/away")   // stands in for a folder elsewhere on the Mac
    try! fm.createDirectory(at: away, withIntermediateDirectories: true)
    try! fm.createSymbolicLink(at: root.appendingPathComponent("01 Pop/Album"), withDestinationURL: away)
    precondition(Player.send([src.path], root: root, folder: "01 Pop", subfolder: "Album").note.hasPrefix("Not copied"))
    precondition(try! fm.contentsOfDirectory(atPath: away.path).isEmpty)
    try! fm.removeItem(at: root.appendingPathComponent("01 Pop/Album"))
    precondition(Player.send([src.path], root: root, folder: "01 Pop", subfolder: "Real").note == "On the player in 01 Pop")
    try! Player.delete(root.appendingPathComponent("01 Pop/Real/a.flac"), rel: "01 Pop/Real/a.flac", root: root)
    let scanned = Player.scan(root)!.folders
    precondition(scanned.map(\.name) == ["01 Pop"] && scanned[0].songs.map(\.name) == ["a.flac"])

    try! Player.delete(scanned[0].songs[0].id, rel: "01 Pop/a.flac", root: root)
    precondition(Player.scan(root)!.folders[0].songs.isEmpty)
    precondition(try! String(contentsOf: recent, encoding: .utf8) == "#EXTM3U\r\n../01 Pop/old.flac\r\n")
    precondition(Player.send([src.path], root: root.appendingPathComponent("gone"), folder: "x", subfolder: nil).note.contains("not plugged in"))
    precondition(Player.cleanAndEject("/Users").ok == false)

    // Playlists: append once, copy another playlist's style when empty, make and read back.
    precondition(M3U.appending("01 Pop/a.flac", to: ["#EXTM3U"], sample: "/02 Rock/x.mp3") == ["#EXTM3U", "/01 Pop/a.flac"])
    precondition(M3U.appending("01 POP/OLD.flac", to: list) == list)
    precondition(M3U.appending("02 Rock/z.flac", to: list).last == "../02 Rock/z.flac")
    guard case .success(let made) = Player.makePlaylist("Road: Trip", root: root) else { preconditionFailure("make") }
    precondition(made.lastPathComponent == "Road Trip.m3u")
    if case .success = Player.makePlaylist("Road Trip", root: root) { preconditionFailure("duplicate allowed") }
    if case .success = Player.makePlaylist("  ", root: root) { preconditionFailure("blank allowed") }
    try! M3U.edit(made) { M3U.appending("01 Pop/old.flac", to: $0, sample: "../x/y.flac") }
    let read = Player.readPlaylists(root)
    precondition(read.map(\.name) == ["Recently Added", "Road Trip"])
    precondition(read[1].entries == ["01 Pop/old.flac"] && read[1].sample == "../01 Pop/old.flac")
    precondition(read[1].missing == ["01 Pop/old.flac"])   // the card holds no old.flac

    // Artist tags: reading a Vorbis comment block, then splitting a tag into artists.
    let comment = Array(be(0, 0)) + [3, 0, 0, 0] + Array("abc".utf8) + [2, 0, 0, 0]
        + [9, 0, 0, 0] + Array("TITLE=Ab!".utf8) + [14, 0, 0, 0] + Array("artist=Junoon!".utf8)
    precondition(Tags.vorbisFields(Data(comment))["ARTIST"] == ["Junoon!"])
    precondition(Tags.artists(in: "A.R. Rahman, Arijit Singh") == ["A.R. Rahman", "Arijit Singh"])
    precondition(Tags.artists(in: "Zain Ali & Zohaib Ali") == ["Zain Ali & Zohaib Ali"])
    precondition(Tags.artists(in: "Bally Sagoo feat. Malkit Singh") == ["Bally Sagoo", "Malkit Singh"])
    precondition(Tags.artists(in: "") == ["Unknown Artist"])

    // FLAC cover: STREAMINFO, then a PICTURE block holding the bytes "IMG!".
    func be(_ n: Int, _ k: Int) -> [UInt8] { (0..<k).reversed().map { UInt8((n >> ($0 * 8)) & 0xFF) } }
    let mime = Array("image/jpeg".utf8), img = Array("IMG!".utf8)
    let pic = be(3, 4) + be(mime.count, 4) + mime + be(0, 4) + be(0, 16) + be(img.count, 4) + img
    let flac = Array("fLaC".utf8) + [0x00] + be(34, 3) + [UInt8](repeating: 0, count: 34) + [0x86] + be(pic.count, 3) + pic
    precondition(Artwork.flacPicture(Data(flac)) == Data(img))
    // Drops: card paths. A folder becomes a subfolder group; non-music files are left out.
    precondition(Player.cardPath(of: root.appendingPathComponent("01 Pop/a.flac"), root: root) == "01 Pop/a.flac")
    precondition(Player.cardPath(of: URL(fileURLWithPath: "/Users/x/a.flac"), root: root) == nil)
    let drop = root.appendingPathComponent("drop/Album")
    try! fm.createDirectory(at: drop, withIntermediateDirectories: true)
    try! Data("x".utf8).write(to: drop.appendingPathComponent("1.flac"))
    try! Data("x".utf8).write(to: drop.appendingPathComponent("notes.txt"))
    try! Data("x".utf8).write(to: root.appendingPathComponent("drop/loose.mp3"))
    let groups = Player.dropGroups([root.appendingPathComponent("drop/loose.mp3"), drop, root.appendingPathComponent("drop/x.txt")])
    precondition(groups.count == 2 && groups[0].subfolder == nil && groups[0].files.count == 1)
    precondition(groups[1].subfolder == "Album" && groups[1].files.map { ($0 as NSString).lastPathComponent } == ["1.flac"])
    // An album with two discs that share file names keeps both. A bad file does not stop the rest.
    for d in ["Disc 1", "Disc 2"] {
        try! fm.createDirectory(at: root.appendingPathComponent("drop/Set/" + d), withIntermediateDirectories: true)
        try! Data(d.utf8).write(to: root.appendingPathComponent("drop/Set/\(d)/01.flac"))
    }
    let discs = Player.dropGroups([root.appendingPathComponent("drop/Set")])
    precondition(discs.map(\.subfolder) == ["Set/Disc 1", "Set/Disc 2"])
    let one = root.appendingPathComponent("drop/Set/Disc 1/01.flac").path, two = root.appendingPathComponent("drop/Set/Disc 2/01.flac").path
    let mixed = Player.send(["/nowhere/bad.flac", one], root: root, folder: "02 Mix", subfolder: nil, replace: false)
    precondition(mixed.rels == ["02 Mix/01.flac"] && mixed.note.hasPrefix("Copied 1 of 2 to 02 Mix. Could not copy bad.flac"))
    precondition(Player.send([one], root: root, folder: "02 Mix", subfolder: nil, replace: false).note == "Already on the player in 02 Mix")
    precondition(Player.send([two], root: root, folder: "02 Mix", subfolder: nil, replace: false).rels == ["02 Mix/01 2.flac"])
    precondition(Player.send([two], root: root, folder: "02 Mix", subfolder: nil, replace: false).rels == ["02 Mix/01 2.flac"])   // no "01 3"
    precondition(try! String(contentsOf: root.appendingPathComponent("02 Mix/01.flac"), encoding: .utf8) == "Disc 1")
    let halted = Player.send([one], root: root, folder: "02 Mix", subfolder: "Stop", isStopped: { true })
    precondition(halted.rels.isEmpty && halted.note.hasPrefix("Stopped"))

    var long = Data(count: 3 << 20)
    let l1 = root.appendingPathComponent("drop/l1.flac"), l2 = root.appendingPathComponent("drop/l2.flac")
    try! long.write(to: l1); try! long.write(to: l2)
    precondition(Player.sameSong(l1, l2))
    long[long.count - 1] = 1
    try! long.write(to: l2)
    precondition(!Player.sameSong(l1, l2) && !Player.sameSong(l1, src) && !Player.sameSong(l1, root))

    // Rename: the file moves and playlists follow. A name in use is refused.
    try! M3U.edit(recent) { _ in ["#EXTM3U", "../02 Mix/01.flac"] }
    try! Player.relocate("02 Mix/01.flac", to: "01 Pop/First.flac", root: root)
    precondition(M3U.read(recent) == ["#EXTM3U", "../01 Pop/First.flac"])
    precondition((try? Player.relocate("02 Mix/01 2.flac", to: "01 Pop/First.flac", root: root)) == nil)
    precondition(Player.scan(root)!.loose.songs.map(\.name) == ["a.flac"])   // loose on the card
    precondition(Player.cleanName(" AC/DC: Live? ") == "ACDC Live" && Player.cleanName("..") == nil)

    // Playlist order: a drop moves songs with their #EXTINF line or adds new ones there.
    let order = ["#EXTM3U", "../a.mp3", "#EXTINF:1,B", "../b.mp3", "../c.mp3"]
    precondition(M3U.inserting(["b.mp3"], at: 0, in: order) == ["#EXTM3U", "#EXTINF:1,B", "../b.mp3", "../a.mp3", "../c.mp3"])
    precondition(M3U.inserting(["a.mp3"], at: 3, in: order) == ["#EXTM3U", "#EXTINF:1,B", "../b.mp3", "../c.mp3", "../a.mp3"])
    precondition(M3U.inserting(["n.mp3"], at: 1, in: order)[2] == "../n.mp3")
    let twice = ["#EXTM3U", "../a.mp3", "../b.mp3", "../a.mp3"]
    precondition(M3U.inserting(["a.mp3"], at: 0, in: twice) == ["#EXTM3U", "../a.mp3", "../a.mp3", "../b.mp3"])
    precondition(M3U.removing(entries: [(2, "a.mp3")], from: twice) == ["#EXTM3U", "../a.mp3", "../b.mp3"])
    precondition(M3U.removing(entries: [(1, "a.mp3")], from: twice) == twice)
    let shared = root.appendingPathComponent("Playlists/shared.m3u")
    try! Data("#EXTM3U\n".utf8).write(to: shared)
    DispatchQueue.concurrentPerform(iterations: 40) { i in try! M3U.edit(shared) { M3U.appending("\(i).mp3", to: $0) } }
    precondition(M3U.read(shared).filter(M3U.isEntry).count == 40)   // no edit lost
    let urls = (0..<20).map { URL(fileURLWithPath: "/\($0)") }
    let mix = NowPlaying.shuffled(urls, first: 7)
    precondition(mix[0] == urls[7] && Set(mix) == Set(urls) && mix.count == 20)
    var info = [UInt8](repeating: 0, count: 34)
    (info[10], info[11], info[12], info[15], info[16], info[17]) = (0x0A, 0xC4, 0x42, 0x06, 0xBA, 0xA8)   // 44,100 Hz, 441,000 samples
    precondition(Tags.seconds(streamInfo: Data(info)) == 10)
    precondition(Artwork.flacPicture(Data(flac.prefix(60))) == nil && Artwork.flacPicture(Data("nope".utf8)) == nil)
}
