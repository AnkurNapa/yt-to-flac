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
                if player.isCopying { CopyBar(); Divider() }
                NowPlayingBar(now: now)
                Divider()
                statusBar
            }
        }
        .frame(minWidth: 760, minHeight: 560)
        .toolbar {
            ToolbarItem {
                Button { now.stop(); player.cleanAndEjectCard() } label: { Label("Clean and Eject", systemImage: "eject") }
                    .disabled(!player.isMounted || player.busy || player.isCopying)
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
                Label("Albums", systemImage: "square.stack").tag("albums")
                if let loose = player.loose {
                    Label(loose.name, systemImage: "music.note").badge(loose.songs.count).tag("loose")
                }
            }
            Section {
                ForEach(player.folders) { f in
                    Label(f.name, systemImage: "folder").badge(f.songs.count).tag("folder:" + f.name)
                        .dropDestination(for: URL.self) { urls, _ in dropOnFolder(urls, f.name); return true }
                }
            } header: {
                HStack {
                    Text("Folders")
                    Spacer()
                    Button { if let n = askName("New Folder", "It is made on the card.", button: "Create") { player.newFolder(named: n) } } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("New Folder").disabled(!player.isMounted)
                }
            }
            Section {
                ForEach(player.playlists) { list in
                    Label(list.name, systemImage: "music.note.list").badge(list.entries.count).tag("list:" + list.id.path)
                        .dropDestination(for: URL.self) { urls, _ in dropOnPlaylist(urls, list); return true }
                        .contextMenu {
                            Button("Rename...") { rename(list) }
                            Button("Delete Playlist...") { player.pendingPlaylistDelete = list }
                        }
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
            groupedView(choice: $player.artist, icon: "music.mic", names: \.artists)
                .dropDestination(for: URL.self) { urls, _ in askFolder(for: urls); return true }
        } else if section == "albums" {
            groupedView(choice: $player.album, icon: "square.stack", names: { [$0.album] }, byTrack: true)
                .dropDestination(for: URL.self) { urls, _ in askFolder(for: urls); return true }
        } else if section == "loose", let loose = player.loose {
            songList(title: loose.name, folders: [loose], showBar: false)
                .dropDestination(for: URL.self) { urls, _ in askFolder(for: urls); return true }
        } else if section.hasPrefix("folder:"), let f = player.folders.first(where: { "folder:" + $0.name == section }) {
            songList(title: f.name, folders: [f], showBar: false)
                .dropDestination(for: URL.self) { urls, _ in player.importFiles(urls, into: f.name); return true }
        } else {
            songList(title: "All Songs", folders: player.allFolders, showBar: true)
                .dropDestination(for: URL.self) { urls, _ in askFolder(for: urls); return true }
        }
    }

    private func header(_ title: String, _ subtitle: String, play: (() -> Void)?, shuffle: (() -> Void)? = nil) -> some View {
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
            if let shuffle {
                Button(action: shuffle) { Label("Shuffle", systemImage: "shuffle") }.controlSize(.large)
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
    }

    /// Rows for the song table: every song in these folders that matches the search, in the chosen order.
    /// Kept until the card, the search or the order changes, as sorting a big card takes a while.
    private func items(_ folders: [PlayerFolder]) -> [SongItem] {
        let q = player.search.trimmingCharacters(in: .whitespaces).lowercased()
        let key = RowKey(scan: player.scanCount, folders: folders.map(\.id), search: q, sort: player.songSort)
        if let kept = player.rowCache, kept.key == key { return kept.rows }
        let rows = folders.flatMap { f in f.songs.map { SongItem(song: $0, folder: f) } }
            .filter { row in q.isEmpty || [row.title, row.folderName, row.artist, row.album].contains { $0.lowercased().contains(q) } }
            .sorted(using: player.songSort)
        player.rowCache = (key, rows)
        return rows
    }

    /// Artists or albums down the left like Music, their songs on the right. A song by two artists shows under both.
    private func groupedView(choice: Binding<String?>, icon: String, names: (SongItem) -> [String], byTrack: Bool = false) -> some View {
        let all = items(player.allFolders)
        var groups: [String: [SongItem]] = [:]
        for row in all { for n in names(row) { groups[n, default: []].append(row) } }
        let sorted = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let chosen = choice.wrappedValue.flatMap { groups[$0] == nil ? nil : $0 } ?? sorted.first
        var rows = chosen.flatMap { groups[$0] } ?? []
        // Album order until a column header is clicked.
        if byTrack && player.songSort == Player.titleOrder { rows.sort { ($0.song.tags.track, $0.rel) < ($1.song.tags.track, $1.rel) } }
        return HStack(spacing: 0) {
            List(selection: Binding(get: { chosen }, set: { choice.wrappedValue = $0 })) {
                ForEach(sorted, id: \.self) { name in
                    HStack {
                        Text(name).lineLimit(1)
                        Spacer()
                        Text("\(groups[name]?.count ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(Optional(name))
                }
            }
            .listStyle(.inset)
            .frame(width: 220)
            Divider()
            if let chosen {
                songTable(title: chosen, rows: rows, showBar: false)
            } else {
                ContentUnavailableView("No songs", systemImage: icon)
            }
        }
    }

    private func songList(title: String, folders: [PlayerFolder], showBar: Bool) -> some View {
        songTable(title: title, rows: items(folders), showBar: showBar)
    }

    private func songTable(title: String, rows: [SongItem], showBar: Bool) -> some View {
        let urls = rows.map(\.id)
        return VStack(spacing: 0) {
            header(title, "\(rows.count) songs · \(lengthText(rows.reduce(0) { $0 + $1.seconds })) · \(bytes(rows.reduce(0) { $0 + $1.bytes }))",
                   play: rows.isEmpty ? nil : { now.play(urls, at: 0) }, shuffle: rows.isEmpty ? nil : { shufflePlay(urls) })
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
                .width(min: 200, ideal: 320)
                TableColumn("Time", value: \.seconds) { row in Text(row.seconds > 0 ? timeText(row.seconds) : "").monospacedDigit() }.width(min: 44, ideal: 50, max: 70)
                TableColumn("Artist", value: \.artist).width(min: 100, ideal: 150)
                TableColumn("Album", value: \.album).width(min: 100, ideal: 150)
                TableColumn("Folder", value: \.folderName).width(min: 90, ideal: 120)
                TableColumn("Added", value: \.added) { row in Text(row.added, format: .dateTime.day().month().year()) }.width(min: 80, ideal: 95, max: 120)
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
            Button("Play Next") { now.playNext(chosen.map(\.id)) }
            Menu("Add to Playlist") {
                ForEach(player.playlists) { list in
                    Button(list.name) { chosen.forEach { player.add($0.rel, to: list) } }
                }
                if !player.playlists.isEmpty { Divider() }
                Button("New Playlist...") { askNewPlaylist(adding: chosen.map(\.rel)) }
            }
            Menu("Move to Folder") {
                ForEach(player.folders) { f in Button(f.name) { move(chosen, to: f.name) } }
            }
            if chosen.count == 1 { Button("Rename...") { rename(chosen[0]) } }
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
                header(list.name, "\(list.entries.count) songs", play: rows.isEmpty ? nil : { now.play(urls, at: 0) }, shuffle: rows.isEmpty ? nil : { shufflePlay(urls) })
                Button(role: .destructive) { player.pendingPlaylistDelete = list } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete this playlist").padding(.trailing, 20)
            }
            if list.entries.isEmpty {
                ContentUnavailableView("Empty playlist", systemImage: "music.note.list",
                                       description: Text("Drag songs here, or right-click them and choose Add to Playlist."))
                    .dropDestination(for: URL.self) { urls, _ in dropOnPlaylist(urls, list); return true }
            } else {
                Table(of: PlaylistRow.self, selection: $player.selectedRows) {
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
                } rows: {
                    // Drag a row to change the order. While searching the places shown are not the real ones, so drops go last.
                    ForEach(rows) { row in TableRow(row).draggable(row.url) }
                        .dropDestination(for: URL.self) { at, urls in dropOnPlaylist(urls, list, at: q.isEmpty ? at : list.entries.count) }
                }
                .contextMenu(forSelectionType: PlaylistRow.ID.self) { ids in
                    Button("Play") { if let i = rows.firstIndex(where: { ids.contains($0.id) }) { now.play(urls, at: i) } }
                    Button("Play Next") { now.playNext(rows.filter { ids.contains($0.id) }.map(\.url)) }
                    Button("Move to Top") { player.insert(rows.filter { ids.contains($0.id) }.map(\.url), in: list, at: 0) }
                    Button("Remove from \(list.name)") { player.remove(rows.filter { ids.contains($0.id) }, from: list) }
                } primaryAction: { ids in
                    if let i = rows.firstIndex(where: { ids.contains($0.id) && $0.there }) { now.play(urls, at: i) }
                }
                .onDeleteCommand { player.remove(rows.filter { player.selectedRows.contains($0.id) }, from: list) }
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
        if !player.message.isEmpty { return player.message }
        return "Battery charge and health show on the player only: it does not report them over USB."
    }

    // MARK: actions

    /// Asks for a name. An NSAlert keeps the text field out of SwiftUI state, which these tools cannot compile.
    private func askName(_ title: String, _ info: String, value: String = "", button: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        field.placeholderString = "Name"
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    private func rename(_ list: Playlist) {
        if let n = askName("Rename Playlist", "Its songs stay as they are.", value: list.name, button: "Rename") { player.renamePlaylist(list, to: n) }
    }

    private func rename(_ row: SongItem) {
        guard let n = askName("Rename Song", "This changes the file name on the card. Playlists follow it.", value: row.title, button: "Rename") else { return }
        guard let clean = Player.cleanName(n) else { player.message = "Give the song a name."; return }
        if row.id == now.current { now.stop() }
        player.relocate([row], name: clean)
    }

    private func move(_ rows: [SongItem], to folder: String) {
        if rows.contains(where: { $0.id == now.current }) { now.stop() }
        player.relocate(rows, folder: folder)
    }

    private func shufflePlay(_ urls: [URL]) {
        now.isShuffled = true
        now.play(urls, at: Int.random(in: urls.indices))
    }

    /// Songs from the Mac are copied in. Songs already on the card move to the folder, as in Finder.
    private func dropOnFolder(_ urls: [URL], _ folder: String) {
        let ids = Set(urls.map(\.standardizedFileURL.path))
        let rows = player.allFolders.flatMap { f in f.songs.map { SongItem(song: $0, folder: f) } }
            .filter { ids.contains($0.id.standardizedFileURL.path) && $0.folderName != folder }
        if !rows.isEmpty { move(rows, to: folder) }
        if rows.count < urls.count { player.importFiles(urls, into: folder) }
    }

    /// Songs on the card go straight into the playlist. Songs from the Mac are copied to a folder first.
    private func dropOnPlaylist(_ urls: [URL], _ list: Playlist, at index: Int? = nil) {
        if let index { player.insert(urls, in: list, at: index) } else { player.addDropped(urls, to: list) }
        askFolder(for: urls, addTo: list)
    }

    private func askNewPlaylist() { askNewPlaylist(adding: []) }

    private func askNewPlaylist(adding rels: [String]) {
        guard let name = askName("New Playlist", "It is saved in the Playlists folder on the card.", button: "Create") else { return }
        guard let made = player.newPlaylist(named: name) else { return }
        // Appended one by one against the file, so each add sees the songs before it.
        for rel in rels { player.add(rel, to: Player.readPlaylists(player.root).first { $0.id == made.id } ?? made) }
    }

    /// Songs dropped on All Songs, Artists, Albums or a playlist have no folder yet, so ask for one.
    private func askFolder(for urls: [URL], addTo list: Playlist? = nil) {
        guard urls.contains(where: { Player.cardPath(of: $0, root: player.root) == nil }) else { return }
        guard !player.folders.isEmpty else { player.message = "Make a folder on the card first: press + next to Folders."; return }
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
            player.importFiles(urls, into: folder, addTo: list)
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

// MARK: - Copying

/// Which song is being copied, where it is going and how far along the whole batch is.
struct CopyBar: View {
    @ObservedObject var status = CopyStatus.shared

    var body: some View {
        let c = status.now
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(c.songs == 0 ? "Stopping..." : "Copying \(min(c.done + 1, c.songs)) of \(c.songs) to \(c.folder)").font(.headline).lineLimit(1)
                Spacer()
                Text("\(Int(c.fraction * 100))%").font(.headline).monospacedDigit()
                Button { Player.shared.stopCopying() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Stop copying. Songs already copied stay.").accessibilityLabel("Stop copying")
            }
            ProgressView(value: c.fraction).accessibilityLabel("Copying to the player")
            Text(c.name.isEmpty ? "Starting..." : c.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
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
            toggle("shuffle", "Shuffle", on: now.isShuffled) { now.isShuffled.toggle() }
            Button(action: now.previous) { Image(systemName: "backward.fill") }
                .keyboardShortcut(.leftArrow, modifiers: .command).help("Previous")
            Button(action: now.toggle) { Image(systemName: now.isPlaying ? "pause.fill" : "play.fill").font(.title2) }
                .keyboardShortcut(.space, modifiers: [])
            Button(action: now.next) { Image(systemName: "forward.fill") }
                .keyboardShortcut(.rightArrow, modifiers: .command).help("Next")
            toggle(now.repeats == .one ? "repeat.1" : "repeat", "Repeat", on: now.repeats != .off) {
                now.repeats = NowPlaying.Repeat(rawValue: (now.repeats.rawValue + 1) % 3) ?? .off
            }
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
            upNext
            Slider(value: $now.volume, in: 0...1) { Text("Volume") } minimumValueLabel: { Image(systemName: "speaker.fill") }
                maximumValueLabel: { Image(systemName: "speaker.wave.3.fill") }
                .labelsHidden().controlSize(.mini).frame(width: 110).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    /// The next songs in the queue. Choosing one jumps to it.
    private var upNext: some View {
        let next = Array(now.queue.enumerated().dropFirst(now.index + 1).prefix(25))
        return Menu {
            Section("Up Next") {
                ForEach(next, id: \.offset) { i, url in
                    Button(url.deletingPathExtension().lastPathComponent) { now.jump(to: i) }
                }
            }
        } label: { Image(systemName: "list.bullet") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(next.isEmpty).help("Up Next").accessibilityLabel("Up Next")
    }

    private func toggle(_ icon: String, _ name: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).foregroundStyle(on ? Color.accentColor : .secondary) }
            .help(name).accessibilityLabel(name).accessibilityValue(on ? "On" : "Off")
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
    var artist: String { song.tags.artist.isEmpty ? "Unknown Artist" : song.tags.artist }
    var artists: [String] { Tags.artists(in: song.tags.artist) }
    var album: String { song.tags.album.isEmpty ? "Unknown Album" : song.tags.album }
    var seconds: Double { song.tags.seconds }
    var added: Date { song.added }
    var kind: String { song.id.pathExtension.uppercased() }
    var bytes: Int64 { song.bytes }
    var rel: String { folder.rel(song) }
}

/// "42 min" or "3 hr 5 min", as Music shows under a playlist.
func lengthText(_ seconds: Double) -> String {
    let m = Int(seconds / 60)
    return m < 60 ? "\(m) min" : "\(m / 60) hr \(m % 60) min"
}

struct PlaylistRow: Identifiable {
    let number: Int, rel: String, url: URL, there: Bool
    var id: Int { number }
}
