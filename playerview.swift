// The Echo Mini window: a sidebar like Music's (library, folders, playlists, device) and a now playing bar.
import SwiftUI
import AppKit

struct PlayerView: View {
    @ObservedObject var player = Player.shared
    @ObservedObject var now = NowPlaying.shared

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            VStack(spacing: 0) {
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                if let c = player.copying { copyBar(c); Divider() }
                NowPlayingBar(now: now)
                Divider()
                statusBar
            }
        }
        .frame(minWidth: 760, minHeight: 560)
        .toolbar {
            ToolbarItem {
                Button { now.stop(); player.cleanAndEjectCard() } label: { Label("Clean and Eject", systemImage: "eject") }
                    .disabled(!player.isMounted || player.busy || player.copying != nil)
                    .help("Removes the ._ files macOS leaves on the card, then ejects it")
            }
        }
        .onAppear { player.refresh() }
        .searchable(text: $player.search, placement: .toolbar, prompt: "Search the card")
        .alert("Delete from the player?",
               isPresented: Binding(get: { !player.pendingDelete.isEmpty }, set: { if !$0 { player.pendingDelete = [] } }),
               presenting: player.pendingDelete) { items in
            Button("Delete", role: .destructive) {
                if items.contains(where: { $0.song.id == now.current }) { now.stop() }
                player.delete(items)
            }
            Button("Cancel", role: .cancel) {}
        } message: { items in
            Text((items.count == 1 ? items[0].song.name : "\(items.count) songs")
                 + " will be removed from the card and from its playlists. This cannot be undone.")
        }
        .alert("Delete this playlist?",
               isPresented: Binding(get: { player.pendingPlaylistDelete != nil }, set: { if !$0 { player.pendingPlaylistDelete = nil } }),
               presenting: player.pendingPlaylistDelete) { list in
            Button("Delete", role: .destructive) { player.deletePlaylist(list) }
            Button("Cancel", role: .cancel) {}
        } message: { list in
            Text("Only the playlist \(list.name) goes. Its songs stay on the card.")
        }
    }

    // MARK: sidebar

    /// The list scrolls; the Echo Mini status stays pinned underneath it.
    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarList
            Divider()
            deviceCard
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 230)
    }

    private var sidebarList: some View {
        List(selection: $player.section) {
            Section("Library") {
                Label("All Songs", systemImage: "music.note").tag("all")
                Label("Artists", systemImage: "music.mic").tag("artists")
                ForEach(player.folders) { f in
                    Label(f.name, systemImage: "folder").badge(f.songs.count).tag("folder:" + f.name)
                        .dropDestination(for: URL.self) { urls, _ in player.importFiles(urls, into: f.name); return true }
                }
            }
            Section {
                ForEach(player.playlists) { list in
                    Label(list.name, systemImage: "music.note.list").badge(list.entries.count).tag("list:" + list.id.path)
                        .dropDestination(for: URL.self) { urls, _ in player.addDropped(urls, to: list); return true }
                }
            } header: {
                HStack {
                    Text("Playlists")
                    Spacer()
                    Button(action: askNewPlaylist) { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("New Playlist").disabled(!player.isMounted)
                }
            }
            Section("Device") {
                Label("Firmware", systemImage: "cpu").tag("firmware")
            }
        }
        .listStyle(.sidebar)
    }

    /// The player at the foot of the sidebar: name, songs and a small storage bar.
    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sdcard").foregroundStyle(player.isMounted ? Color.accentColor : .secondary)
                Text("Echo Mini").font(.headline)
            }
            if player.isMounted {
                StorageBar(music: player.musicBytes, total: player.totalBytes, free: player.freeBytes, compact: true)
            } else {
                Text("Card not plugged in").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: detail

    @ViewBuilder private var detail: some View {
        let section = player.section ?? "all"
        if section == "firmware" {
            firmware
        } else if !player.isMounted {
            ContentUnavailableView {
                Label("Plug in the music card", systemImage: "sdcard")
            } description: {
                Text("Connect the Echo Mini with its SD card in, or choose the card if it has another name.")
            } actions: {
                Button("Choose Card...", action: chooseCard)
            }
        } else if section.hasPrefix("list:"), let list = player.playlists.first(where: { "list:" + $0.id.path == section }) {
            playlistDetail(list)
        } else if section == "artists" {
            artistsView
                .dropDestination(for: URL.self) { urls, _ in askFolder(for: urls); return true }
        } else if section.hasPrefix("folder:"), let f = player.folders.first(where: { "folder:" + $0.name == section }) {
            songList(title: f.name, folders: [f], showBar: false)
                .dropDestination(for: URL.self) { urls, _ in player.importFiles(urls, into: f.name); return true }
        } else {
            songList(title: "All Songs", folders: player.folders, showBar: true)
                .dropDestination(for: URL.self) { urls, _ in askFolder(for: urls); return true }
        }
    }

    /// Which song is being copied, where it is going and how far along the whole batch is.
    private func copyBar(_ c: CopyProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Copying \(min(c.done + 1, c.songs)) of \(c.songs) to \(c.folder)").font(.headline)
                Spacer()
                Text("\(Int(c.fraction * 100))%").font(.headline).monospacedDigit()
            }
            ProgressView(value: c.fraction).accessibilityLabel("Copying to the player")
            Text(c.name.isEmpty ? "Starting..." : c.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func header(_ title: String, _ subtitle: String, play: (() -> Void)?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.largeTitle.bold())
                Text(subtitle).foregroundStyle(.secondary)
            }
            Spacer()
            if let play {
                Button(action: play) { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
    }

    /// Rows for the song table: every song in these folders that matches the search, in the chosen order.
    private func items(_ folders: [PlayerFolder]) -> [SongItem] {
        let q = player.search.trimmingCharacters(in: .whitespaces).lowercased()
        return folders.flatMap { f in f.songs.map { SongItem(song: $0, folder: f) } }
            .filter { q.isEmpty || $0.title.lowercased().contains(q) || $0.folderName.lowercased().contains(q)
                || $0.artist.lowercased().contains(q) }
            .sorted(using: player.songSort)
    }

    /// Artists down the left like Music, their songs on the right. A song by two artists shows under both.
    private var artistsView: some View {
        let all = items(player.folders)
        var count: [String: Int] = [:]
        for row in all { for a in Tags.artists(in: row.song.artist) { count[a, default: 0] += 1 } }
        let names = count.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let chosen = player.artist.flatMap { count[$0] == nil ? nil : $0 } ?? names.first
        return HStack(spacing: 0) {
            List(selection: $player.artist) {
                ForEach(names, id: \.self) { name in
                    HStack {
                        Text(name).lineLimit(1)
                        Spacer()
                        Text("\(count[name] ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(Optional(name))
                }
            }
            .listStyle(.inset)
            .frame(width: 240)
            Divider()
            if let chosen {
                songTable(title: chosen, rows: all.filter { Tags.artists(in: $0.song.artist).contains(chosen) }, showBar: false)
            } else {
                ContentUnavailableView("No artists", systemImage: "music.mic")
            }
        }
    }

    private func songList(title: String, folders: [PlayerFolder], showBar: Bool) -> some View {
        songTable(title: title, rows: items(folders), showBar: showBar)
    }

    private func songTable(title: String, rows: [SongItem], showBar: Bool) -> some View {
        let urls = rows.map(\.id)
        return VStack(spacing: 0) {
            header(title, "\(rows.count) songs · \(bytes(rows.reduce(0) { $0 + $1.bytes }))",
                   play: rows.isEmpty ? nil : { now.play(urls, at: 0) })
            if showBar {
                StorageBar(music: player.musicBytes, total: player.totalBytes, free: player.freeBytes, compact: false)
                    .padding(.horizontal, 20).padding(.bottom, 10)
            }
            Table(of: SongItem.self, selection: $player.selectedSongs, sortOrder: $player.songSort) {
                TableColumn("Title", value: \.title) { row in
                    HStack(spacing: 8) {
                        Image(systemName: now.current == row.id ? "speaker.wave.2.fill" : "music.note")
                            .foregroundStyle(now.current == row.id ? Color.accentColor : .secondary).frame(width: 16)
                        Text(row.title).fontWeight(now.current == row.id ? .semibold : .regular)
                    }
                }
                .width(min: 220, ideal: 380)
                TableColumn("Artist", value: \.artist).width(min: 120, ideal: 170)
                TableColumn("Folder", value: \.folderName).width(min: 120, ideal: 170)
                TableColumn("Kind", value: \.kind).width(min: 40, ideal: 48, max: 60)
                TableColumn("Size", value: \.bytes) { row in Text(bytes(row.bytes)).monospacedDigit() }.width(min: 60, ideal: 70, max: 90)
            } rows: {
                // Rows drag out as files: onto a playlist in the sidebar, or into Finder.
                ForEach(rows) { row in TableRow(row).draggable(row.id) }
            }
            .contextMenu(forSelectionType: URL.self) { ids in
                songMenu(ids, rows: rows, urls: urls)
            } primaryAction: { ids in
                if let first = urls.firstIndex(where: ids.contains) { now.play(urls, at: first) }
            }
            .onDeleteCommand { askDelete(player.selectedSongs, rows: rows) }
        }
    }

    @ViewBuilder private func songMenu(_ ids: Set<URL>, rows: [SongItem], urls: [URL]) -> some View {
        let chosen = rows.filter { ids.contains($0.id) }
        if !chosen.isEmpty {
            Button("Play") { if let i = urls.firstIndex(where: ids.contains) { now.play(urls, at: i) } }
            Menu("Add to Playlist") {
                ForEach(player.playlists) { list in
                    Button(list.name) { chosen.forEach { player.add($0.rel, to: list) } }
                }
                if !player.playlists.isEmpty { Divider() }
                Button("New Playlist...") { askNewPlaylist(adding: chosen.map(\.rel)) }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(chosen.map(\.id)) }
            Divider()
            Button(chosen.count == 1 ? "Delete from Player..." : "Delete \(chosen.count) Songs from Player...") {
                askDelete(ids, rows: rows)
            }
        }
    }

    private func askDelete(_ ids: Set<URL>, rows: [SongItem]) {
        player.pendingDelete = rows.filter { ids.contains($0.id) }.map { PendingDelete(song: $0.song, folder: $0.folder) }
    }

    private func playlistDetail(_ list: Playlist) -> some View {
        let q = player.search.trimmingCharacters(in: .whitespaces).lowercased()
        let rows = list.entries.enumerated().map { i, rel in
            PlaylistRow(number: i + 1, rel: rel, url: player.url(for: rel), there: !list.missing.contains(rel))
        }.filter { q.isEmpty || $0.rel.lowercased().contains(q) }
        let urls = rows.map(\.url)
        return VStack(spacing: 0) {
            HStack {
                header(list.name, "\(list.entries.count) songs", play: rows.isEmpty ? nil : { now.play(urls, at: 0) })
                Button(role: .destructive) { player.pendingPlaylistDelete = list } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete this playlist").padding(.trailing, 20)
            }
            if list.entries.isEmpty {
                ContentUnavailableView("Empty playlist", systemImage: "music.note.list",
                                       description: Text("Drag songs here from All Songs, or right-click them and choose Add to Playlist."))
                    .dropDestination(for: URL.self) { urls, _ in player.addDropped(urls, to: list); return true }
            } else {
                Table(rows) {
                    TableColumn("#") { row in Text("\(row.number)").foregroundStyle(.secondary).monospacedDigit() }.width(32)
                    TableColumn("Title") { row in
                        HStack(spacing: 8) {
                            Image(systemName: now.current == row.url ? "speaker.wave.2.fill" : "music.note")
                                .foregroundStyle(now.current == row.url ? Color.accentColor : .secondary).frame(width: 16)
                            Text(row.url.deletingPathExtension().lastPathComponent)
                                .fontWeight(now.current == row.url ? .semibold : .regular)
                        }
                    }
                    TableColumn("Folder") { row in
                        Text(row.there ? row.url.deletingLastPathComponent().lastPathComponent : "Not on the card")
                            .foregroundStyle(row.there ? Color.primary : Color.orange)
                    }
                }
                .contextMenu(forSelectionType: PlaylistRow.ID.self) { ids in
                    Button("Play") { if let i = rows.firstIndex(where: { ids.contains($0.id) }) { now.play(urls, at: i) } }
                    Button("Remove from \(list.name)") { rows.filter { ids.contains($0.id) }.forEach { player.remove($0.rel, from: list) } }
                } primaryAction: { ids in
                    if let i = rows.firstIndex(where: { ids.contains($0.id) && $0.there }) { now.play(urls, at: i) }
                }
            }
        }
    }

    private var firmware: some View {
        VStack(spacing: 0) {
            header("Firmware", "Update the Echo Mini's software", play: nil)
            Divider()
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
    }

    private var statusBar: some View {
        HStack {
            if player.busy { ProgressView().controlSize(.small) }
            Text(statusText).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var statusText: String {
        if !now.problem.isEmpty { return now.problem }
        if !player.message.isEmpty { return player.message }
        return "Battery charge and health show on the player only: it does not report them over USB."
    }

    // MARK: actions

    /// Asks for a name. An NSAlert keeps the text field out of SwiftUI state, which these tools cannot compile.
    private func askNewPlaylist() { askNewPlaylist(adding: []) }

    private func askNewPlaylist(adding rels: [String]) {
        let alert = NSAlert()
        alert.messageText = "New Playlist"
        alert.informativeText = "It is saved in the Playlists folder on the card."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Playlist name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let made = player.newPlaylist(named: field.stringValue) else { return }
        // Appended one by one against the file, so each add sees the songs before it.
        for rel in rels { player.add(rel, to: Player.readPlaylists(player.root).first { $0.id == made.id } ?? made) }
    }

    /// Songs dropped on All Songs or Artists have no folder yet, so ask for one.
    private func askFolder(for urls: [URL]) {
        guard urls.contains(where: { Player.cardPath(of: $0, root: player.root) == nil }), !player.folders.isEmpty else { return }
        DispatchQueue.main.async {   // let the drop finish before the alert takes over
            let alert = NSAlert()
            alert.messageText = "Copy to which folder?"
            let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
            menu.addItems(withTitles: player.folders.map(\.name))
            if let usual = player.sendFolder { menu.selectItem(withTitle: usual) }
            alert.accessoryView = menu
            alert.addButton(withTitle: "Copy")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn, let folder = menu.titleOfSelectedItem else { return }
            player.importFiles(urls, into: folder)
        }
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

// MARK: - Now playing

struct NowPlayingBar: View {
    @ObservedObject var now: NowPlaying
    @ObservedObject var clock = PlaybackClock.shared

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let art = now.artwork {
                    Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                } else {
                    ZStack { Color.secondary.opacity(0.15); Image(systemName: "music.note").foregroundStyle(.secondary) }
                }
            }
            .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 6))
            Button(action: now.previous) { Image(systemName: "backward.fill") }
            Button(action: now.toggle) { Image(systemName: now.isPlaying ? "pause.fill" : "play.fill").font(.title2) }
                .keyboardShortcut(.space, modifiers: [])
            Button(action: now.next) { Image(systemName: "forward.fill") }
            VStack(alignment: .leading, spacing: 2) {
                Text(now.current == nil ? "Not playing" : now.title).lineLimit(1).font(.callout.weight(.medium))
                if now.current != nil {
                    HStack(spacing: 8) {
                        Text(timeText(clock.position)).monospacedDigit()
                        Slider(value: Binding(get: { clock.position }, set: { now.seek($0) }), in: 0...max(1, clock.duration))
                            .controlSize(.mini)
                        Text(timeText(clock.duration)).monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .disabled(now.queue.isEmpty)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

/// Music, other files and free space on the card, like iTunes showed for an iPod.
struct StorageBar: View {
    let music: Int64, total: Int64, free: Int64
    var compact = false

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
            .frame(height: compact ? 6 : 12)
            .clipShape(Capsule())
            if compact {
                Text("\(bytes(free)) free of \(bytes(total))").font(.caption).foregroundStyle(.secondary)
            } else {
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

/// One song in the table. Sorting keys are plain values so the column headers can sort them.
struct SongItem: Identifiable {
    let song: Song
    let folder: PlayerFolder
    var id: URL { song.id }
    var title: String { song.id.deletingPathExtension().lastPathComponent }
    var folderName: String { folder.name }
    var artist: String { song.artist.isEmpty ? "Unknown Artist" : song.artist }
    var kind: String { song.id.pathExtension.uppercased() }
    var bytes: Int64 { song.bytes }
    var rel: String { folder.name + "/" + song.name }
}

struct PlaylistRow: Identifiable {
    let number: Int, rel: String, url: URL, there: Bool
    var id: Int { number }
}
