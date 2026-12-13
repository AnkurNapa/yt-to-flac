// YT to FLAC: paste a YouTube link or playlist, get FLAC (or 320 kbps MP3) files.
// The download work lives in yt2flac.sh (bundled in Resources); this file is the window and the queue.
import SwiftUI
import AppKit
import Combine

// MARK: - Link rules

/// What a pasted link is. Mirrors the rules the app shows under the link box.
enum LinkKind: Equatable {
    case empty, invalid, video, videoInPlaylist, playlist, mix

    init(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { self = .empty; return }
        guard let comps = URLComponents(string: text), let scheme = comps.scheme,
              scheme.hasPrefix("http"), let host = comps.host, !host.isEmpty else { self = .invalid; return }
        let items = comps.queryItems ?? []
        let list = items.first { $0.name == "list" }?.value
        let hasVideo = items.contains { $0.name == "v" } || host.contains("youtu.be")
        guard let list, !list.isEmpty else { self = .video; return }
        if list.hasPrefix("RD") && !list.hasPrefix("RDCLAK") { self = .mix }   // auto Mix: endless; RDCLAK is a Music album
        else if hasVideo { self = .videoInPlaylist }
        else { self = .playlist }
    }

    var canDownload: Bool { self != .empty && self != .invalid }
}

// MARK: - One download

enum JobState: Equatable { case queued, starting, downloading, converting, done, failed(String), cancelled }

final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let url: String
    let wholePlaylist: Bool
    let folder: String
    let format: String   // "flac" or "mp3", passed to yt2flac.sh
    let playerFolder: String?   // Echo Mini genre folder to copy into when done
    @Published var playerNote = ""
    @Published var title: String
    @Published var trackTitle = ""
    @Published var thumbnail: URL?
    @Published var state: JobState = .queued
    @Published var trackProgress = 0.0
    @Published var trackIndex: Int?
    @Published var trackCount: Int?
    @Published var saved: [String] = []
    @Published var errors: [String] = []
    var process: Process?
    var cancelRequested = false

    init(url: String, wholePlaylist: Bool, folder: String, format: String = "flac", playerFolder: String? = nil) {
        self.url = url
        self.wholePlaylist = wholePlaylist
        self.folder = folder
        self.format = format
        self.playerFolder = playerFolder
        self.title = url
    }

    var isActive: Bool { [.starting, .downloading, .converting].contains(state) }
    var isFinished: Bool {
        switch state { case .done, .failed, .cancelled: return true; default: return false }
    }
    var overallProgress: Double {
        guard let i = trackIndex, let n = trackCount, n > 0 else { return trackProgress }
        return min(1, (Double(i - 1) + trackProgress) / Double(n))
    }

    func reset() {
        state = .queued; trackProgress = 0; trackIndex = nil; trackCount = nil
        saved = []; errors = []; process = nil; cancelRequested = false; trackTitle = ""; playerNote = ""
    }

    /// One line of yt2flac.sh output in app mode (@ITEM, @PROG, @POST, @DONE or an ERROR).
    func handle(_ line: String) {
        if line.hasPrefix("@ITEM ") {
            let f = line.dropFirst(6).components(separatedBy: "\t")
            guard f.count >= 5 else { return }
            trackIndex = Int(f[0]); trackCount = Int(f[1]); thumbnail = URL(string: f[2])
            let name = f[4...].joined(separator: " ")
            if wholePlaylist, f[3] != "NA" { title = f[3]; trackTitle = name } else { title = name }
            trackProgress = 0; state = .downloading
        } else if line.hasPrefix("@PROG ") {
            let pct = line.dropFirst(6).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")
            if let p = Double(pct) { trackProgress = p / 100; state = .downloading }
        } else if line.hasPrefix("@POST ") {
            if !line.hasSuffix("Concat") { trackProgress = 1; state = .converting }
        } else if line.hasPrefix("@DONE ") {
            saved.append(String(line.dropFirst(6)))
        } else if line.hasPrefix("ERROR:") {
            errors.append(Job.friendly(line))
        }
    }

    /// "ERROR: [youtube] abc123: Video unavailable" becomes "Video unavailable".
    static func friendly(_ line: String) -> String {
        var s = line.replacingOccurrences(of: "ERROR: ", with: "")
        if s.hasPrefix("["), let r = s.range(of: ": ") { s = String(s[r.upperBound...]) }
        return s.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Queue, one download at a time

final class Downloader: ObservableObject {
    static let shared = Downloader()
    @Published var jobs: [Job] = []
    private var watchers: [UUID: AnyCancellable] = [:]

    var hasWork: Bool { jobs.contains { $0.isActive || $0.state == .queued } }

    func add(url: String, wholePlaylist: Bool, folder: String, format: String, playerFolder: String?) {
        enqueue(Job(url: url, wholePlaylist: wholePlaylist, folder: folder, format: format, playerFolder: playerFolder))
    }

    /// Retry goes to the top of the list, so it runs after jobs already waiting.
    func retry(_ job: Job) {
        jobs.removeAll { $0.id == job.id }
        job.reset()
        enqueue(job)
    }

    private func enqueue(_ job: Job) {
        // Re-publish job changes so the footer summary stays current.
        watchers[job.id] = job.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        jobs.insert(job, at: 0)
        pump()
    }

    func cancel(_ job: Job) {
        if job.state == .queued { job.state = .cancelled; return }
        guard let p = job.process, p.isRunning else { return }
        job.cancelRequested = true
        kill(-p.processIdentifier, SIGTERM)   // the script runs in its own process group: stops yt-dlp and ffmpeg too
    }

    func cancelAll() { jobs.filter { !$0.isFinished }.forEach(cancel) }
    func clearFinished() { jobs.filter(\.isFinished).forEach(forget) }
    func remove(_ job: Job) { cancel(job); forget(job) }
    private func forget(_ job: Job) { watchers[job.id] = nil; jobs.removeAll { $0.id == job.id } }

    /// Start the oldest waiting job when nothing is running.
    private func pump() {
        guard !jobs.contains(where: \.isActive),
              let next = jobs.last(where: { $0.state == .queued }) else { return }
        start(next)
    }

    private func start(_ job: Job) {
        guard let script = Bundle.main.path(forResource: "yt2flac", ofType: "sh") else {
            job.state = .failed("The app is missing its download script. Run build.sh again.")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [script] + (job.wholePlaylist ? ["--playlist"] : []) + [job.url]
        var env = ProcessInfo.processInfo.environment
        env["YT2FLAC_UI"] = "1"
        env["YT2FLAC_DIR"] = job.folder
        env["YT2FLAC_FORMAT"] = job.format
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        let reader = LineReader()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // End of output: lines were queued to main first, so finish runs after them.
                handle.readabilityHandler = nil
                let rest = reader.flush()
                p.waitUntilExit()
                let code = p.terminationStatus
                DispatchQueue.main.async { rest.forEach(job.handle); self?.finish(job, p, code: code) }
                return
            }
            let lines = reader.feed(data)
            DispatchQueue.main.async { lines.forEach(job.handle) }
        }

        p.terminationHandler = { [weak self] proc in
            // Normally the pipe closes first. If a stray child holds it open, finish anyway.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.finish(job, proc, code: proc.terminationStatus) }
        }

        job.state = .starting
        job.process = p
        do { try p.run() } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            job.state = .failed("Could not start the downloader: \(error.localizedDescription)")
            pump()
        }
    }

    private func finish(_ job: Job, _ p: Process, code: Int32) {
        guard job.process === p else { return }   // already finished
        job.process = nil
        if job.cancelRequested {
            job.state = .cancelled
        } else if !job.saved.isEmpty {
            job.state = .done
            NSSound(named: "Glass")?.play()
            copyToPlayer(job)
        } else {
            job.state = .failed(job.errors.last ?? "The download stopped (code \(code)).")
        }
        pump()
    }
}

extension Downloader {
    /// Sends a finished download to the Echo Mini card, if one was chosen when it was added.
    func copyToPlayer(_ job: Job) {
        guard let folder = job.playerFolder, let first = job.saved.first else { return }
        let files = job.saved, root = Player.shared.root
        let sub = job.wholePlaylist ? URL(fileURLWithPath: first).deletingLastPathComponent().lastPathComponent : nil
        job.playerNote = "Copying to the player..."
        DispatchQueue.global(qos: .utility).async {
            let note = Player.send(files, root: root, folder: folder, subfolder: sub)
            DispatchQueue.main.async { job.playerNote = note; Player.shared.refresh() }
        }
    }
}

/// Splits a byte stream into lines.
final class LineReader {
    private var buffer = Data()
    func feed(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            lines.append(line.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        return lines
    }
    /// Whatever is left after the last newline.
    func flush() -> [String] {
        defer { buffer = Data() }
        return buffer.isEmpty ? [] : [String(decoding: buffer, as: UTF8.self)]
    }
}

// MARK: - Window

/// The link box state. A model rather than @State: the command line tools lack SwiftUI's State macro plugin.
final class LinkForm: ObservableObject {
    static let shared = LinkForm()
    @Published var link = ""
    @Published var wholePlaylist = false
    var lastAdded = ""
    var lastClipboard = -1   // NSPasteboard changeCount already offered
}

struct ContentView: View {
    @ObservedObject var dl = Downloader.shared
    @AppStorage("saveFolder") private var folder = NSHomeDirectory() + "/Downloads"
    @AppStorage("audioFormat") private var format = "flac"
    @ObservedObject private var form = LinkForm.shared
    @ObservedObject private var player = Player.shared
    @Environment(\.openWindow) private var openWindow
    @FocusState private var linkFocused: Bool

    private var kind: LinkKind { LinkKind(form.link) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            queue
            Divider()
            footer
        }
        .frame(minWidth: 580, minHeight: 520)
        .onAppear {
            prefillFromClipboard(); linkFocused = true
            if CommandLine.arguments.contains("--open-player") { openWindow(id: "player") }   // for screenshots and checks
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            prefillFromClipboard()
        }
    }

    // Link box, playlist choice and save folder.
    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "link").foregroundStyle(.secondary)
                    TextField("Paste a YouTube link or playlist", text: $form.link)
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .focused($linkFocused)
                        .onSubmit(add)
                    if !form.link.isEmpty {
                        Button { form.link = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless).foregroundStyle(.tertiary).help("Clear")
                    }
                    Button(action: paste) { Image(systemName: "doc.on.clipboard") }
                        .buttonStyle(.borderless).help("Paste link")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(linkFocused ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: linkFocused ? 2 : 1))

                Button(action: add) { Text("Download").frame(minWidth: 80) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!kind.canDownload)
            }

            hint.frame(height: 24, alignment: .leading)   // fixed: a blank hint must not stretch the header

            HStack(spacing: 6) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text("Save to").foregroundStyle(.secondary)
                Text(prettyPath(folder)).lineLimit(1).truncationMode(.middle)
                Button("Change...", action: chooseFolder).buttonStyle(.link)
                Spacer()
                Picker("", selection: $format) {
                    Text("FLAC").tag("flac")
                    Text("MP3 320").tag("mp3")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("FLAC keeps YouTube's best audio with no further loss. MP3 320 kbps plays on anything.")
            }
            .font(.callout)

            HStack(spacing: 6) {
                Image(systemName: "sdcard").foregroundStyle(.secondary)
                Text("Echo Mini").foregroundStyle(.secondary)
                if player.isMounted {
                    Picker("", selection: $player.sendTo) {
                        Text("Keep on Mac only").tag("")
                        ForEach(player.folders) { f in Text("Also copy to \(f.name)").tag(f.name) }
                    }
                    .labelsHidden().fixedSize()
                } else {
                    Text("not plugged in").foregroundStyle(.tertiary)
                }
                Spacer()
                Button("Manage Player...") { openWindow(id: "player") }.buttonStyle(.link)
            }
            .font(.callout)
        }
        .padding(16)
    }

    @ViewBuilder private var hint: some View {
        switch kind {
        case .videoInPlaylist:
            HStack(spacing: 10) {
                Text("This video is part of a playlist.").foregroundStyle(.secondary)
                Picker("", selection: $form.wholePlaylist) {
                    Text("This video").tag(false)
                    Text("Whole playlist").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        case .playlist:
            Label("The whole playlist will be saved in its own folder.", systemImage: "music.note.list")
                .foregroundStyle(.secondary)
        case .mix:
            Label("This is a YouTube Mix, so only this video will be saved.", systemImage: "info.circle")
                .foregroundStyle(.secondary)
        case .invalid:
            Label("That doesn't look like a link.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .empty, .video:
            EmptyView()
        }
    }

    @ViewBuilder private var queue: some View {
        if dl.jobs.isEmpty {
            ContentUnavailableView("No downloads yet", systemImage: "waveform",
                                   description: Text("Paste a YouTube link above and press Download."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(dl.jobs) { job in JobRow(job: job, dl: dl) }
            }
            .listStyle(.inset)
        }
    }

    private var footer: some View {
        HStack {
            Text(summary).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("Clear Finished") { dl.clearFinished() }
                .disabled(!dl.jobs.contains(where: \.isFinished))
            Button { NSWorkspace.shared.open(URL(fileURLWithPath: folder)) } label: {
                Label("Open Folder", systemImage: "folder")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var summary: String {
        let active = dl.jobs.filter { $0.isActive || $0.state == .queued }.count
        let done = dl.jobs.filter { $0.state == .done }.count
        let failed = dl.jobs.filter { if case .failed = $0.state { return true }; return false }.count
        var parts: [String] = []
        if active > 0 { parts.append("\(active) in progress") }
        if done > 0 { parts.append("\(done) done") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "Ready" : parts.joined(separator: " · ")
    }

    // MARK: actions

    private func add() {
        let url = form.link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind.canDownload else { return }
        let whole = kind == .playlist || (kind == .videoInPlaylist && form.wholePlaylist)
        dl.add(url: url, wholePlaylist: whole, folder: folder, format: format, playerFolder: player.sendFolder)
        form.lastAdded = url
        form.link = ""
        form.wholePlaylist = false
    }

    private func paste() {
        if let s = NSPasteboard.general.string(forType: .string) {
            form.link = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Fill the box from the clipboard when it holds a fresh YouTube link.
    private func prefillFromClipboard() {
        let board = NSPasteboard.general
        guard form.link.isEmpty, board.changeCount != form.lastClipboard,
              let s = board.string(forType: .string) else { return }
        form.lastClipboard = board.changeCount
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if text != form.lastAdded, LinkKind(text).canDownload, text.contains("youtu") { form.link = text }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.directoryURL = URL(fileURLWithPath: folder)
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}

func prettyPath(_ path: String) -> String {
    path.hasPrefix(NSHomeDirectory()) ? "~" + path.dropFirst(NSHomeDirectory().count) : path
}

// MARK: - One row in the queue

struct JobRow: View {
    @ObservedObject var job: Job
    let dl: Downloader

    var body: some View {
        HStack(spacing: 12) {
            thumb
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if job.wholePlaylist { Image(systemName: "music.note.list").foregroundStyle(.secondary) }
                    Text(job.title).font(.headline).lineLimit(1).truncationMode(.tail)
                }
                if job.isActive || job.state == .queued {
                    ProgressView(value: job.state == .queued ? 0 : job.overallProgress)
                        .progressViewStyle(.linear)
                }
                Text(status).font(.caption).foregroundStyle(statusColor).lineLimit(2)
                    .help(job.errors.joined(separator: "\n"))
            }
            Spacer(minLength: 8)
            actions
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(job.url, forType: .string)
            }
            if job.state == .done { Button("Show in Finder", action: reveal) }
            Divider()
            Button("Remove from List") { dl.remove(job) }
        }
    }

    private var thumb: some View {
        ZStack(alignment: .bottomTrailing) {
            AsyncImage(url: job.thumbnail) { img in
                img.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
            }
            .frame(width: 88, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            badge.padding(3)
        }
    }

    @ViewBuilder private var badge: some View {
        switch job.state {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white, .red)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        switch job.state {
        case .queued, .starting, .downloading, .converting:
            iconButton("xmark.circle.fill", help: "Cancel") { dl.cancel(job) }
        case .done:
            iconButton("magnifyingglass.circle.fill", help: "Show in Finder", action: reveal)
        case .failed, .cancelled:
            iconButton("arrow.clockwise.circle.fill", help: "Try again") { dl.retry(job) }
        }
    }

    private func iconButton(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.title2) }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(help)
    }

    private var trackPrefix: String {
        guard job.wholePlaylist, let i = job.trackIndex, let n = job.trackCount else { return "" }
        return "Track \(i) of \(n) · "
    }

    private var status: String {
        switch job.state {
        case .queued: return "Waiting"
        case .starting: return job.wholePlaylist ? "Reading the playlist..." : "Starting..."
        case .downloading: return trackPrefix + "Downloading \(Int(job.trackProgress * 100))%" + trackName
        case .converting: return trackPrefix + "Converting to \(formatName)" + trackName
        case .done:
            let note = job.playerNote.isEmpty ? "" : " · " + job.playerNote
            guard job.wholePlaylist else { return "Saved as \(formatName)" + note }
            let skipped = job.errors.count
            return "Saved \(job.saved.count) tracks" + (skipped > 0 ? " · \(skipped) could not be saved (hover for why)" : "") + note
        case .failed(let msg): return msg
        case .cancelled: return "Cancelled"
        }
    }

    private var formatName: String { job.format == "mp3" ? "MP3" : "FLAC" }

    private var trackName: String { job.trackTitle.isEmpty ? "" : " · " + job.trackTitle }

    private var statusColor: Color {
        switch job.state {
        case .done: return .green
        case .failed: return .red
        default: return .secondary
        }
    }

    private func reveal() {
        guard let first = job.saved.first else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: first)])
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard Downloader.shared.hasWork else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Downloads are still running"
        alert.informativeText = "Quitting stops them. Finished files are kept."
        alert.addButton(withTitle: "Keep Downloading")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ note: Notification) { Downloader.shared.cancelAll() }
}

@main
struct YTtoFLACApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
    }

    var body: some Scene {
        Window("YT to FLAC", id: "main") { ContentView() }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 640, height: 600)
        Window("Echo Mini", id: "player") { PlayerView() }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 980, height: 680)
    }
}

/// Run with --selftest: link rules and output parsing.
func selfTest() {
    precondition(LinkKind("") == .empty)
    precondition(LinkKind("hello") == .invalid)
    precondition(LinkKind("https://www.youtube.com/watch?v=abc") == .video)
    precondition(LinkKind("https://youtu.be/abc?list=PL1") == .videoInPlaylist)
    precondition(LinkKind("https://www.youtube.com/watch?v=abc&list=PL1") == .videoInPlaylist)
    precondition(LinkKind("https://www.youtube.com/playlist?list=PL1") == .playlist)
    precondition(LinkKind("https://www.youtube.com/watch?v=abc&list=RDabc") == .mix)
    precondition(LinkKind("https://music.youtube.com/playlist?list=RDCLAK5uy_abc") == .playlist)

    let job = Job(url: "u", wholePlaylist: true, folder: "/tmp")
    job.handle("@ITEM 2\t4\thttps://i.ytimg.com/x.jpg\tMy List\tSong | Artist")
    precondition(job.title == "My List" && job.trackTitle == "Song | Artist" && job.trackCount == 4)
    job.handle("@PROG  50.0%")
    precondition(abs(job.overallProgress - 0.375) < 0.001 && job.state == .downloading)
    job.handle("@POST ExtractAudio")
    precondition(job.state == .converting)
    job.handle("@DONE /tmp/My List/2 - Song.flac")
    job.handle("ERROR: [youtube] abc: Video unavailable")
    precondition(job.saved.count == 1 && job.errors == ["Video unavailable"])

    let reader = LineReader()
    precondition(reader.feed(Data("a\nb".utf8)) == ["a"] && reader.feed(Data("c\n".utf8)) == ["bc"])
    precondition(reader.feed(Data("tail".utf8)).isEmpty && reader.flush() == ["tail"] && reader.flush().isEmpty)
    playerSelfTest()
    print("selftest ok")
}
