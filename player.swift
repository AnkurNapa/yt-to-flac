// The Snowsky Echo Mini side: send finished downloads to its SD card, browse and delete songs,
// install firmware, then clean the Mac helper files off and eject.
import SwiftUI
import AppKit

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

    /// Reads, changes and writes a playlist, keeping its line endings and byte order mark.
    static func edit(_ url: URL, _ change: ([String]) -> [String]) throws {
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

struct Song: Identifiable { let id: URL; let name: String; let bytes: Int64; var artist = "" }
struct PlayerFolder: Identifiable { let id: URL; let name: String; let songs: [Song] }
struct PendingDelete { let song: Song; let folder: PlayerFolder }
/// Every copy now queued or running, added together, for the progress bar.
struct CopyProgress {
    var folder = "", name = "", songs = 0, done = 0, bytes: Int64 = 0, total: Int64 = 0
    var fraction: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : 0 }
}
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
    @Published private(set) var folders: [PlayerFolder] = []
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var drives: [Drive] = []   // every ejectable drive, for firmware
    @Published private(set) var playlists: [Playlist] = []
    @Published var section: String? = "all"   // sidebar choice: all, folder:<name>, list:<path>, firmware
    @Published var pendingPlaylistDelete: Playlist?
    @Published var message = ""
    @Published var busy = false
    @Published var copying: CopyProgress?   // nil when no songs are being copied
    var pendingCopies = 0
    static let copyQueue = DispatchQueue(label: "yt2flac.copy", qos: .userInitiated)   // one copy at a time
    private var isScanning = false, scanAgain = false
    private var watcher: FSEventStreamRef?, watched = ""
    @Published var pendingDelete: [PendingDelete] = []   // waiting for the user to confirm
    @Published var search = ""
    @Published var artist: String?   // chosen in the Artists view
    @Published var selectedSongs = Set<URL>()
    @Published var songSort = [KeyPathComparator(\SongItem.title)]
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
    var musicBytes: Int64 { folders.reduce(0) { $0 + $1.songs.reduce(0) { $0 + $1.bytes } } }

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

    static func scan(_ root: URL) -> (folders: [PlayerFolder], free: Int64, total: Int64)? {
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
        return (folders, Int64(vals?.volumeAvailableCapacity ?? 0), Int64(vals?.volumeTotalCapacity ?? 0))
    }

    static func songs(in dir: URL) -> [Song] {
        guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey],
                                                        options: [.skipsHiddenFiles]) else { return [] }
        let depth = dir.resolvingSymlinksInPath().pathComponents.count   // the walk may hand back resolved paths
        var out: [Song] = []
        for case let url as URL in walk where audio.contains(url.pathExtension.lowercased()) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            out.append(Song(id: url, name: url.resolvingSymlinksInPath().pathComponents.dropFirst(depth).joined(separator: "/"),
                            bytes: Int64(size), artist: Tags.artist(url, size: size)))
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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

    /// Copies finished downloads into a folder on the card and puts them at the top of Recently Added.
    /// Runs on copyQueue. Returns a short line for the download row. onProgress gets the song, the bytes just
    /// written and whether that song is now finished.
    static func send(_ files: [String], root: URL, folder: String, subfolder: String?,
                     onProgress: (String, Int64, Bool) -> Void = { _, _, _ in }) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return "Player not plugged in, not copied" }
        var dir = root.appendingPathComponent(folder)
        var rel = folder
        if let sub = subfolder, !sub.isEmpty { dir.appendPathComponent(sub); rel += "/" + sub }
        var copied: [String] = []
        var failure: String?
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            return "Could not copy to the player: \(error.localizedDescription)"
        }
        for f in files {
            let src = URL(fileURLWithPath: f)
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            let part = dir.appendingPathComponent(".copying")   // hidden, so a half-copied song is never listed
            do {
                try copyBytes(src, to: part) { onProgress(src.lastPathComponent, $0, false) }
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: part, to: dest)
                copied.append(rel + "/" + src.lastPathComponent)
                onProgress(src.lastPathComponent, 0, true)
            } catch {
                try? fm.removeItem(at: part)
                failure = error.localizedDescription
                break
            }
        }
        if let recent = playlists(root).first(where: { $0.lastPathComponent.lowercased().contains("recently added") }) {
            try? M3U.edit(recent) { lines in copied.reversed().reduce(lines) { M3U.adding($1, to: $0) } }
        }
        if let failure { return "Copied \(copied.count) of \(files.count) to the player: \(failure)" }
        return files.count == 1 ? "On the player in \(folder)" : "\(copied.count) tracks on the player in \(folder)"
    }

    /// Copies in 1 MB steps, reporting each. Skips the Mac's write cache, so progress is what the card really holds.
    static func copyBytes(_ src: URL, to dest: URL, onBytes: (Int64) -> Void) throws {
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
            onBytes(Int64(chunk.count))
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
        var failed: [String] = []
        for p in items {
            do { try Player.delete(p.song.id, rel: p.folder.name + "/" + p.song.name, root: root) } catch {
                failed.append("\(p.song.name): \(error.localizedDescription)")
            }
        }
        message = failed.isEmpty ? (items.count == 1 ? "Deleted \(items[0].song.name)" : "Deleted \(items.count) songs")
                                 : "Could not delete " + failed.joined(separator: "; ")
        selectedSongs = []
        refresh()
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
        let note = Player.send([src.path], root: root, folder: "01 Pop", subfolder: nil) { sent += $1; finished += $2 ? 1 : 0 }
        precondition(note == "On the player in 01 Pop")
    }
    precondition(sent == 2 && finished == 2)
    precondition(try! Data(contentsOf: outside) == Data("keep".utf8))   // the planted link was not followed
    precondition(try! Data(contentsOf: root.appendingPathComponent("01 Pop/a.flac")) == Data("x".utf8))
    precondition(!fm.fileExists(atPath: root.appendingPathComponent("01 Pop/.copying").path))
    precondition(try! String(contentsOf: recent, encoding: .utf8) == "#EXTM3U\r\n../01 Pop/a.flac\r\n../01 Pop/old.flac\r\n")
    let scanned = Player.scan(root)!.folders
    precondition(scanned.map(\.name) == ["01 Pop"] && scanned[0].songs.map(\.name) == ["a.flac"])

    try! Player.delete(scanned[0].songs[0].id, rel: "01 Pop/a.flac", root: root)
    precondition(Player.scan(root)!.folders[0].songs.isEmpty)
    precondition(try! String(contentsOf: recent, encoding: .utf8) == "#EXTM3U\r\n../01 Pop/old.flac\r\n")
    precondition(Player.send([src.path], root: root.appendingPathComponent("gone"), folder: "x", subfolder: nil).contains("not plugged in"))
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
    precondition(Tags.vorbisArtist(Data(comment)) == "Junoon!")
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
    precondition(Artwork.flacPicture(Data(flac.prefix(60))) == nil && Artwork.flacPicture(Data("nope".utf8)) == nil)
}
