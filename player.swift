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

    /// Reads, changes and writes a playlist, keeping its line endings and byte order mark.
    static func edit(_ url: URL, _ change: ([String]) -> [String]) throws {
        let data = try Data(contentsOf: url)
        var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let bom = text.hasPrefix("\u{FEFF}")
        if bom { text.removeFirst() }
        let crlf = text.contains("\r\n")
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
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

struct Song: Identifiable { let id: URL; let name: String; let bytes: Int64 }
struct PlayerFolder: Identifiable { let id: URL; let name: String; let songs: [Song] }
struct PendingDelete { let song: Song; let folder: PlayerFolder }
struct Drive: Identifiable, Hashable { let id: String; let name: String; let bytes: Int64 }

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
    @Published var tab = "music"
    @Published var message = ""
    @Published var busy = false
    @Published var pendingDelete: PendingDelete?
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

    func refresh() {
        let root = self.root
        DispatchQueue.global(qos: .userInitiated).async {
            let scan = Player.scan(root)
            let drives = Player.ejectableDrives()
            DispatchQueue.main.async {
                guard self.root == root else { return }
                self.isMounted = scan != nil
                self.folders = scan?.folders ?? []
                self.freeBytes = scan?.free ?? 0
                self.totalBytes = scan?.total ?? 0
                self.drives = drives.filter { $0.id != root.path }
                if !self.drives.contains(where: { $0.id == self.firmwareDrive }) { self.firmwareDrive = self.drives.first?.id ?? "" }
            }
        }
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
            out.append(Song(id: url, name: url.resolvingSymlinksInPath().pathComponents.dropFirst(depth).joined(separator: "/"), bytes: Int64(size)))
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
    /// Runs off the main thread. Returns a short line for the download row.
    static func send(_ files: [String], root: URL, folder: String, subfolder: String?) -> String {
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
            do {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: src, to: dest)
                copied.append(rel + "/" + src.lastPathComponent)
            } catch {
                try? fm.removeItem(at: dest)   // no half-copied song left on the card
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

    /// Deletes a song and takes it out of every playlist.
    static func delete(_ song: URL, rel: String, root: URL) throws {
        let fm = FileManager.default
        try fm.removeItem(at: song)
        try? fm.removeItem(at: song.deletingLastPathComponent().appendingPathComponent("._" + song.lastPathComponent))
        for list in playlists(root) { try? M3U.edit(list) { M3U.removing(rel, from: $0) } }
    }

    func delete(_ p: PendingDelete) {
        do {
            try Player.delete(p.song.id, rel: p.folder.name + "/" + p.song.name, root: root)
            message = "Deleted \(p.song.name)"
        } catch {
            message = "Could not delete \(p.song.name): \(error.localizedDescription)"
        }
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

/// Music, other files and free space on the card, like iTunes showed for an iPod.
struct StorageBar: View {
    let music: Int64, total: Int64, free: Int64

    var body: some View {
        let other = max(0, total - free - music)
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                HStack(spacing: 0) {
                    Rectangle().fill(Color.orange).frame(width: width(music, g.size.width))
                    Rectangle().fill(Color.purple.opacity(0.6)).frame(width: width(other, g.size.width))
                    Rectangle().fill(Color.secondary.opacity(0.18))
                }
            }
            .frame(height: 12)
            .clipShape(Capsule())
            HStack(spacing: 14) {
                key(.orange, "Music", music)
                key(.purple.opacity(0.6), "Other", other)
                key(.secondary.opacity(0.3), "Free", free)
                Spacer()
                Text("\(bytes(total)) card").foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }

    private func width(_ part: Int64, _ full: CGFloat) -> CGFloat {
        total > 0 ? full * CGFloat(Double(part) / Double(total)) : 0
    }

    private func key(_ color: Color, _ name: String, _ n: Int64) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name)
            Text(bytes(n)).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

// MARK: - The Echo Mini window

struct PlayerView: View {
    @ObservedObject var player = Player.shared

    var body: some View {
        VStack(spacing: 0) {
            top
            Divider()
            if player.tab == "music" { music } else { firmware }
            Divider()
            bottom
        }
        .frame(minWidth: 600, minHeight: 540)
        .onAppear { player.refresh() }
        .alert("Delete this song from the player?",
               isPresented: Binding(get: { player.pendingDelete != nil }, set: { if !$0 { player.pendingDelete = nil } }),
               presenting: player.pendingDelete) { p in
            Button("Delete", role: .destructive) { player.delete(p) }
            Button("Cancel", role: .cancel) {}
        } message: { p in
            Text("\(p.song.name) is removed from the card and from its playlists. This cannot be undone.")
        }
    }

    private var top: some View {
        HStack(spacing: 12) {
            Image(systemName: "sdcard").font(.title).foregroundStyle(player.isMounted ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Echo Mini").font(.headline)
                Text(cardLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: $player.tab) {
                Text("Music").tag("music")
                Text("Firmware").tag("firmware")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Button { player.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("Look again")
        }
        .padding(16)
    }

    private var cardLine: String {
        guard player.isMounted else { return "Music card not plugged in (looking for \(prettyPath(player.path)))" }
        let songs = player.folders.reduce(0) { $0 + $1.songs.count }
        return "\(songs) songs · \(bytes(player.freeBytes)) free of \(bytes(player.totalBytes))"
    }

    @ViewBuilder private var music: some View {
        if player.isMounted {
            StorageBar(music: player.musicBytes, total: player.totalBytes, free: player.freeBytes)
                .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            List {
                ForEach(player.folders) { f in
                    Section("\(f.name) · \(f.songs.count)") {
                        ForEach(f.songs) { s in
                            HStack {
                                Image(systemName: "music.note").foregroundStyle(.secondary)
                                Text(s.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(bytes(s.bytes)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                Button { player.pendingDelete = PendingDelete(song: s, folder: f) } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Delete from the player")
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView {
                Label("Plug in the music card", systemImage: "sdcard")
            } description: {
                Text("Connect the Echo Mini with its SD card in, or choose the card if it has another name.")
            } actions: {
                Button("Choose Card...", action: chooseCard)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var firmware: some View {
        Form {
            Section {
                Text("Take the SD card out of the player and connect it. Press Download Newest to fetch the latest firmware from FiiO, or choose an IMG file you already have. The 8 GB player takes HIFIECxx.IMG; the 512 MB one takes MINIVxx.IMG. Big updates can wipe the player's internal memory, so keep music on the SD card.")
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Text("Newest from FiiO")
                    Spacer()
                    Text(player.newestFirmware.isEmpty ? "Not checked yet" : player.newestFirmware).foregroundStyle(.secondary)
                    Button("Download Newest") { player.fetchNewestFirmware() }.disabled(player.busy)
                }
                HStack {
                    Text("Firmware file")
                    Spacer()
                    Text(player.firmwareFile?.lastPathComponent ?? "None chosen").foregroundStyle(.secondary)
                    Button("Choose...", action: chooseFirmware)
                }
                Picker("Player memory", selection: $player.firmwareDrive) {
                    if player.drives.isEmpty { Text("No player connected").tag("") }
                    ForEach(player.drives) { d in Text("\(d.name) (\(bytes(d.bytes)))").tag(d.id) }
                }
                if player.isMounted {
                    Label("The SD card is still in. Take it out before updating.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            Section {
                Button("Install Firmware") { player.installFirmware() }
                    .buttonStyle(.borderedProminent)
                    .disabled(player.busy || player.firmwareFile == nil || player.firmwareDrive.isEmpty || player.isMounted)
            }
        }
        .formStyle(.grouped)
    }

    private var bottom: some View {
        HStack {
            if player.busy { ProgressView().controlSize(.small) }
            Text(player.message.isEmpty ? "Battery charge and health show on the player only: it does not report them over USB." : player.message)
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            Button("Clean and Eject") { player.cleanAndEjectCard() }
                .disabled(!player.isMounted || player.busy)
                .help("Removes the ._ files macOS leaves on the card, then ejects it")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func chooseCard() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use This Card"
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        if panel.runModal() == .OK, let url = panel.url { player.path = url.path }
    }

    private func chooseFirmware() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.data]
        panel.prompt = "Use This File"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
        if panel.runModal() == .OK, let url = panel.url { player.firmwareFile = url; player.message = "" }
    }
}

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

    precondition(Player.send([src.path], root: root, folder: "01 Pop", subfolder: nil) == "On the player in 01 Pop")
    precondition(try! String(contentsOf: recent, encoding: .utf8) == "#EXTM3U\r\n../01 Pop/a.flac\r\n../01 Pop/old.flac\r\n")
    let scanned = Player.scan(root)!.folders
    precondition(scanned.map(\.name) == ["01 Pop"] && scanned[0].songs.map(\.name) == ["a.flac"])

    try! Player.delete(scanned[0].songs[0].id, rel: "01 Pop/a.flac", root: root)
    precondition(Player.scan(root)!.folders[0].songs.isEmpty)
    precondition(try! String(contentsOf: recent, encoding: .utf8) == "#EXTM3U\r\n../01 Pop/old.flac\r\n")
    precondition(Player.send([src.path], root: root.appendingPathComponent("gone"), folder: "x", subfolder: nil).contains("not plugged in"))
    precondition(Player.cleanAndEject("/Users").ok == false)
}
