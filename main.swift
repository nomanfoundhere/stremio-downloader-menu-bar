import AppKit
import Combine
import Foundation
import QuartzCore
import SwiftUI

private let serverBase = "http://127.0.0.1:11470"
private let folderDefaultsKey = "downloadFolderPath"
private let appVersion = "3.3"

// MARK: - Data

struct DownloadItem: Identifiable {
    let id: ObjectIdentifier
    let label: String
    var fraction: Double
    var written: Int64
    var total: Int64
}

struct SavedFile: Equatable {
    let url: URL
    var name: String { url.lastPathComponent }
}

struct Choice: Identifiable {
    let id: String
    let title: String
}

struct SurgeError: Error {
    let message: String
}

enum SurgeCLI {
    private static let candidates = ["/opt/homebrew/bin/surge", "/usr/local/bin/surge", "/opt/local/bin/surge"]
    private static let lock = NSLock()
    private static var serverProcess: Process?

    static var executablePath: String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { executablePath != nil }

    static func run(_ arguments: [String]) -> (status: Int32, stdout: String, stderr: String)? {
        guard let path = executablePath else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do { try process.run() } catch { return nil }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: outData, encoding: .utf8) ?? "", String(data: errData, encoding: .utf8) ?? "")
    }

    static func parse(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func serverRunning() -> Bool {
        guard let result = run(["server", "status"]) else { return false }
        let text = result.stdout + result.stderr
        return result.status == 0 && text.contains("is running") && !text.contains("NOT running")
    }

    static func ensureServerRunning() -> Bool {
        if serverRunning() { return true }
        lock.lock()
        if let path = executablePath, serverProcess == nil || serverProcess?.isRunning != true {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["server", "start"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                serverProcess = process
            } catch {}
        }
        lock.unlock()
        for _ in 0..<25 {
            usleep(200_000)
            if serverRunning() { return true }
        }
        return false
    }

    static func add(url: String, output: String) -> Result<String, SurgeError> {
        if !serverRunning(), !ensureServerRunning() {
            return .failure(SurgeError(message: "Could not start the Surge server."))
        }
        guard let result = run(["add", url, "--output", output, "--output-version", "1"]) else {
            return .failure(SurgeError(message: "Could not run the Surge command."))
        }
        switch SurgeRules.parseAddResponse(stdout: result.stdout, stderr: result.stderr, exitStatus: result.status) {
        case .accepted(let id):
            return .success(id)
        case .rejected(let message):
            return .failure(SurgeError(message: message))
        }
    }

    static func list() -> [SurgeListItem]? {
        guard let result = run(["ls", "--output-version", "1"]) else { return nil }
        return SurgeRules.parseList(result.stdout)
    }
}

enum StreamServer {
    static func activeTorrents() -> [ActiveTorrent]? {
        guard let url = URL(string: serverBase + "/stats.json") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let semaphore = DispatchSemaphore(value: 0)
        var data: Data?
        URLSession.shared.dataTask(with: request) { body, _, _ in
            data = body
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 2.5)
        guard let data else { return nil }
        return StatsParser.parse(data)
    }
}

// MARK: - Formatting

private func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func displayInfo(_ file: TorrentFile) -> DisplayInfo {
    Formatting.displayInfo(filename: file.name)
}

private func abbreviatePath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

// MARK: - Model

final class DownloaderModel: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var serverOnline = false
    @Published var torrents: [ActiveTorrent] = []
    @Published var selectedHash: String?
    @Published var selectedIndex: Int?
    @Published var downloads: [DownloadItem] = []
    @Published var lastSaved: SavedFile?
    @Published var lastError: String?
    @Published var copied = false
    @Published var folderPath: String
    @Published var backendID: String {
        didSet { UserDefaults.standard.set(backendID, forKey: "saveBackend") }
    }
    @Published var surgeJobs: [SurgeJob] = []
    @Published var surgeNotice: String?

    private var pending: [ObjectIdentifier: (folder: URL, hint: String)] = [:]
    private var copyResetWork: DispatchWorkItem?
    private var surgeRefreshing = false
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: OperationQueue.main)

    override init() {
        let restored = StartupRules.restore(backendSaved: UserDefaults.standard.string(forKey: "saveBackend"),
                                            folderSaved: UserDefaults.standard.string(forKey: folderDefaultsKey),
                                            jobsData: UserDefaults.standard.data(forKey: "surgeJobs"),
                                            surgeInstalled: SurgeCLI.isInstalled,
                                            defaultFolder: DownloaderModel.defaultDownloadsPath)
        folderPath = restored.folderPath
        backendID = restored.backendID
        surgeJobs = restored.surgeJobs
        super.init()
    }

    private func saveSurgeJobs() {
        if let data = try? JSONEncoder().encode(surgeJobs) {
            UserDefaults.standard.set(data, forKey: "surgeJobs")
        }
    }

    func refreshAll() {
        refreshNow()
        refreshSurgeJobs()
    }

    func performSave() {
        switch BackendRules.plan(selected: backendID, surgeInstalled: SurgeCLI.isInstalled) {
        case .surge:
            downloadViaSurge()
        case .builtin:
            downloadDirect()
        }
    }

    func downloadViaSurge() {
        guard let target, let url = downloadURL(for: target) else { return }
        let info = displayInfo(target.file)
        let label = info.code.map { "\($0) — \(info.title)" } ?? info.title
        let destinationPath = folderPath
        let hint = target.file.name
        lastSaved = nil
        lastError = nil
        surgeNotice = "Sending \(label) to Surge…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SurgeCLI.add(url: url.absoluteString, output: destinationPath)
            DispatchQueue.main.async {
                self.surgeNotice = nil
                switch result {
                case .success(let id):
                    if !self.surgeJobs.contains(where: { $0.id == id }) {
                        self.surgeJobs.append(SurgeJob(id: id, label: label, folderPath: destinationPath, hint: hint))
                        self.saveSurgeJobs()
                    }
                    self.refreshSurgeJobs()
                case .failure(let error):
                    self.lastSaved = nil
                    self.lastError = error.message
                }
            }
        }
    }

    func refreshSurgeJobs() {
        guard !surgeJobs.isEmpty, !surgeRefreshing else { return }
        surgeRefreshing = true
        let tracked = Set(surgeJobs.map { $0.id })
        DispatchQueue.global(qos: .utility).async {
            let items = SurgeCLI.list()
            DispatchQueue.main.async {
                self.surgeRefreshing = false
                guard let items else { return }
                let outcome = SurgeRules.applyPoll(trackedIDs: tracked, current: self.surgeJobs, items: items)
                for job in outcome.completed {
                    let name = job.filename ?? job.hint
                    let url = URL(fileURLWithPath: job.folderPath, isDirectory: true).appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: url.path) {
                        self.lastSaved = SavedFile(url: url)
                        self.lastError = nil
                    }
                }
                if let failed = outcome.failed.last {
                    self.lastError = "Surge could not finish \(failed.label)."
                    self.lastSaved = nil
                }
                if outcome.jobs != self.surgeJobs {
                    self.surgeJobs = outcome.jobs
                    self.saveSurgeJobs()
                }
            }
        }
    }

    static var defaultDownloadsPath: String {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
    }

    var hasCustomFolder: Bool { folderPath != DownloaderModel.defaultDownloadsPath }
    var folderURL: URL { URL(fileURLWithPath: folderPath, isDirectory: true) }
    var folderName: String { folderURL.lastPathComponent }

    func refreshNow() {
        if let result = StreamServer.activeTorrents() {
            serverOnline = true
            torrents = result
        } else {
            serverOnline = false
            torrents = []
        }
    }

    func isSelected(_ torrent: ActiveTorrent, _ file: TorrentFile) -> Bool {
        SelectionRules.isSelected(torrent, file, in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex)
    }

    func select(_ torrent: ActiveTorrent, _ file: TorrentFile) {
        selectedHash = torrent.infoHash
        selectedIndex = file.index
    }

    func moveSelection(by delta: Int) {
        guard let next = SelectionRules.moved(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex, by: delta) else { return }
        selectedHash = next.hash
        selectedIndex = next.index
    }

    var target: (torrent: ActiveTorrent, file: TorrentFile)? {
        guard let target = SelectionRules.target(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex) else { return nil }
        return (target.torrent, target.file)
    }

    private func downloadURL(for target: (torrent: ActiveTorrent, file: TorrentFile)) -> URL? {
        URL(string: SelectionRules.downloadURL(infoHash: target.torrent.infoHash, fileIndex: target.file.index))
    }

    func downloadDirect() {
        guard let target, let url = downloadURL(for: target) else { return }
        let info = displayInfo(target.file)
        let label = info.code.map { "\($0) — \(info.title)" } ?? info.title
        lastSaved = nil
        lastError = nil
        let task = session.downloadTask(with: url)
        let id = ObjectIdentifier(task)
        pending[id] = (folderURL, target.file.name)
        downloads.append(DownloadItem(id: id, label: label, fraction: 0, written: 0, total: 0))
        task.resume()
    }

    func copyURL() {
        guard let target, let url = downloadURL(for: target) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        copied = true
        copyResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.copied = false }
        copyResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where direct downloads are saved"
        panel.directoryURL = folderURL
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.path, forKey: folderDefaultsKey)
            folderPath = url.path
        }
    }

    func resetFolder() {
        UserDefaults.standard.removeObject(forKey: folderDefaultsKey)
        folderPath = DownloaderModel.defaultDownloadsPath
    }

    func openFolder() {
        NSWorkspace.shared.open(folderURL)
    }

    func revealSaved() {
        guard let lastSaved else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastSaved.url])
    }

    func openStremio() {
        let appURL = URL(fileURLWithPath: "/Applications/Stremio.app")
        guard FileManager.default.fileExists(atPath: appURL.path) else { return }
        NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }

    func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Stremio Downloader \(appVersion)"
        alert.informativeText = "Downloads streams from Stremio's local streaming server at 127.0.0.1:11470.\n\nDownload saves the selected episode to your chosen folder through Surge (when the Surge backend is selected) or the built-in downloader, with live progress in the panel. Copy Stream URL puts the local download link on the clipboard."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let id = ObjectIdentifier(downloadTask)
        guard let index = downloads.firstIndex(where: { $0.id == id }) else { return }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : downloads[index].total
        downloads[index].written = totalBytesWritten
        downloads[index].total = total
        downloads[index].fraction = ProgressRules.fraction(written: totalBytesWritten, total: total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let id = ObjectIdentifier(downloadTask)
        guard let entry = pending[id] else { return }
        let manager = FileManager.default
        var name = downloadTask.response?.suggestedFilename ?? entry.hint
        name = name.replacingOccurrences(of: "/", with: "_")
        var destination = entry.folder.appendingPathComponent(name)
        if manager.fileExists(atPath: destination.path) {
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var index = 2
            repeat {
                let candidate = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
                destination = entry.folder.appendingPathComponent(candidate)
                index += 1
            } while manager.fileExists(atPath: destination.path)
        }
        do {
            try manager.moveItem(at: location, to: destination)
            lastSaved = SavedFile(url: destination)
            lastError = nil
        } catch {
            lastSaved = nil
            lastError = "Could not save the file: \(error.localizedDescription)"
        }
        pending[id] = nil
        downloads.removeAll { $0.id == id }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let id = ObjectIdentifier(task)
        pending[id] = nil
        downloads.removeAll { $0.id == id }
        lastSaved = nil
        lastError = error.localizedDescription
    }
}

// MARK: - Theme and shared controls

private let accent = Color(red: 0.42, green: 0.33, blue: 1.0)
private let accentTop = Color(red: 0.486, green: 0.361, blue: 1.0)
private let accentBottom = Color(red: 0.286, green: 0.157, blue: 0.84)
private let panelWidth: CGFloat = 360

struct PressScaleStyle: ButtonStyle {
    var scale: CGFloat = 0.975
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct PointingHandCursor: NSViewRepresentable {
    final class CursorView: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    }
    func makeNSView(context: Context) -> NSView { CursorView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 16
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct DownloadGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        path.move(to: point(0.5, 0.04))
        path.addLine(to: point(0.5, 0.64))
        path.move(to: point(0.22, 0.38))
        path.addLine(to: point(0.5, 0.66))
        path.addLine(to: point(0.78, 0.38))
        path.move(to: point(0.12, 0.92))
        path.addLine(to: point(0.88, 0.92))
        return path
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.042)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.055), lineWidth: 1))
    }
}

private let settingLabelWidth: CGFloat = 74
private let settingControlWidth: CGFloat = 200

struct SettingRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: settingLabelWidth, alignment: .leading)
            content
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
    }
}

struct SegmentedChoice: View {
    let options: [Choice]
    @Binding var selection: String
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = selection == option.id
                Button {
                    guard !selected else { return }
                    if reduceMotion {
                        selection = option.id
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { selection = option.id }
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 20)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(accent.opacity(0.28))
                                    .matchedGeometryEffect(id: "segment", in: namespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .frame(width: settingControlWidth, height: 24)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.055)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.055), lineWidth: 1))
    }
}

struct IconButton: View {
    let icon: String
    let help: String
    var disabled: Bool = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(hovering && !disabled ? 0.11 : 0.055)))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.35) : (hovering ? Color.primary : Color.secondary))
                .scaleEffect(hovering && !disabled && !reduceMotion ? 1.06 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { hovering = inside }
        }
    }
}

struct MiniButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 9.5, weight: .semibold))
                }
                Text(title).font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovering ? 0.10 : 0.055)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(hovering ? 0.12 : 0.065), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle(scale: 0.95))
        .fixedSize()
        .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
    }
}

// MARK: - Header

struct PanelHeader: View {
    @ObservedObject var model: DownloaderModel

    private var statusText: String {
        if !model.serverOnline { return "Streaming server offline" }
        if model.torrents.isEmpty { return "Server online · nothing playing" }
        let fileCount = model.torrents.reduce(0) { $0 + $1.files.count }
        let torrentWord = model.torrents.count == 1 ? "torrent" : "torrents"
        return "Server online · \(model.torrents.count) \(torrentWord) · \(fileCount) files"
    }

    private var statusColor: Color {
        if !model.serverOnline { return .red }
        if model.torrents.isEmpty { return .orange }
        return .green
    }

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [accentTop, accentBottom], startPoint: .topLeading, endPoint: .bottomTrailing))
                DownloadGlyph()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
                    .frame(width: 18, height: 18)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text("Stremio Downloader")
                    .font(.system(size: 15, weight: .semibold))
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            IconButton(icon: "arrow.clockwise", help: "Refresh", action: { model.refreshAll() })
        }
        .padding(.bottom, 14)
    }
}

// MARK: - Stream list

struct DisplayEntry: Identifiable {
    let id: Int
    let file: TorrentFile
    let info: DisplayInfo
}

struct FileListCard: View {
    let torrent: ActiveTorrent
    @ObservedObject var model: DownloaderModel
    @Namespace private var namespace

    private var entries: [DisplayEntry] {
        torrent.files.map { DisplayEntry(id: $0.index, file: $0, info: displayInfo($0)) }
    }

    private var listHeight: CGFloat {
        min(max(CGFloat(torrent.files.count) * 36 + 12, 48), 228)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let selected = entries.first(where: { model.isSelected(torrent, $0.file) }) else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo(selected.id, anchor: .center)
            }
        } else {
            proxy.scrollTo(selected.id, anchor: .center)
        }
    }

    var body: some View {
        let total = torrent.files.reduce(Int64(0)) { $0 + $1.length }
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(Formatting.prettyTorrentName(torrent.name))
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(torrent.files.count) files · \(byteText(total))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            Divider().opacity(0.5)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(entries) { entry in
                            FileRow(entry: entry,
                                    selected: model.isSelected(torrent, entry.file),
                                    playing: torrent.selections.contains(entry.file.index),
                                    namespace: namespace) {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                    model.select(torrent, entry.file)
                                }
                            }
                            .id(entry.id)
                        }
                    }
                    .padding(6)
                }
                .frame(height: listHeight)
                .onAppear { scrollToSelection(proxy, animated: false) }
                .onReceive(model.$selectedHash) { _ in scrollToSelection(proxy, animated: true) }
                .onReceive(model.$selectedIndex) { _ in scrollToSelection(proxy, animated: true) }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.042)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.055), lineWidth: 1))
    }
}

struct FileRow: View {
    let entry: DisplayEntry
    let selected: Bool
    let playing: Bool
    var namespace: Namespace.ID
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(entry.info.code ?? "FILE")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(selected ? accent : Color.primary.opacity(0.65))
                    .padding(.horizontal, 6)
                    .frame(height: 19)
                    .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(selected ? accent.opacity(0.20) : Color.primary.opacity(0.06)))
                Text(entry.info.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if playing {
                    Image(systemName: "play.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(accent)
                        .help("Playing now")
                }
                Text(byteText(entry.file.length))
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .frame(height: 34)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(accent.opacity(0.16))
                        .matchedGeometryEffect(id: "file-selection", in: namespace)
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.05 : 0))
                }
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(accent.opacity(0.35), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .background(PointingHandCursor())
        }
        .buttonStyle(PressScaleStyle(scale: 0.985))
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
        }
    }
}

// MARK: - Actions

struct PrimaryActionButton: View {
    let subtitle: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Download")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.80))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("↩")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.white.opacity(hovering ? 0.26 : 0.18)))
            }
            .padding(.horizontal, 11)
            .frame(height: 48)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: [accentTop.opacity(hovering ? 0.96 : 0.88), accentBottom.opacity(hovering ? 0.96 : 0.88)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(hovering ? 0.36 : 0.18), lineWidth: 1)
            )
            .shadow(color: accentBottom.opacity(hovering ? 0.38 : 0.22), radius: hovering ? 10 : 6, x: 0, y: 3)
            .scaleEffect(hovering && !reduceMotion ? 1.008 : 1)
            .contentShape(Rectangle())
            .background(PointingHandCursor())
        }
        .buttonStyle(PressScaleStyle(scale: 0.982))
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.15)) { hovering = inside }
        }
    }
}

struct SecondaryButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(hovering ? 0.10 : 0.055)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0.07), lineWidth: 1))
            .contentShape(Rectangle())
            .background(PointingHandCursor())
        }
        .buttonStyle(PressScaleStyle(scale: 0.98))
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.14)) { hovering = inside }
        }
    }
}

// MARK: - Saving card

struct SavingCard: View {
    @ObservedObject var model: DownloaderModel
    var onOpen: () -> Void
    var onChange: () -> Void
    var onReset: () -> Void

    var body: some View {
        SettingsCard {
            SettingRow(label: "Save with") {
                if SurgeCLI.isInstalled {
                    SegmentedChoice(options: [Choice(id: BackendRules.surgeID, title: "Surge"), Choice(id: BackendRules.builtinID, title: "Built-in")],
                                    selection: $model.backendID)
                } else {
                    Text("Built-in (Surge not found)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(width: settingControlWidth, alignment: .leading)
                }
            }
            Divider().opacity(0.5).padding(.leading, 10)
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(accent.opacity(0.16))
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                }
                .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 1) {
                    Text(abbreviatePath(model.folderPath))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(model.hasCustomFolder ? "Custom folder" : "Default folder")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    MiniButton(title: "Open", action: onOpen)
                    MiniButton(title: "Change…", action: onChange)
                    if model.hasCustomFolder {
                        IconButton(icon: "arrow.counterclockwise", help: "Reset to Downloads", action: onReset)
                            .scaleEffect(0.88)
                            .frame(width: 25, height: 25)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
        }
    }
}

// MARK: - Download cards

struct DownloadProgressCard: View {
    let item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(item.label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(Int((item.fraction * 100).rounded()))%")
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(accent)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LinearGradient(colors: [accentTop, accentBottom], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, geo.size.width * CGFloat(min(max(item.fraction, 0), 1))))
                        .animation(.easeOut(duration: 0.25), value: item.fraction)
                }
            }
            .frame(height: 6)
            HStack {
                Text(item.total > 0 ? "\(byteText(item.written)) of \(byteText(item.total))" : "\(byteText(item.written)) downloaded")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Text("from Stremio's local server")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.042)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.055), lineWidth: 1))
    }
}

struct SurgeProgressCard: View {
    let job: SurgeJob

    var body: some View {
        let fraction = ProgressRules.fraction(written: job.downloaded, total: job.total)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(job.label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(job.total > 0 ? "\(Int((fraction * 100).rounded()))%" : "Queued")
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(accent)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LinearGradient(colors: [accentTop, accentBottom], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, geo.size.width * CGFloat(min(max(fraction, 0), 1))))
                        .animation(.easeOut(duration: 0.25), value: fraction)
                }
            }
            .frame(height: 6)
            HStack(spacing: 4) {
                Text(job.total > 0 ? "\(byteText(job.downloaded)) of \(byteText(job.total))" : "Waiting for Surge…")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if job.speed > 0 {
                    Text("· \(byteText(Int64(job.speed)))/s")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("via Surge")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.042)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.055), lineWidth: 1))
    }
}

struct PendingCard: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.75)
                .frame(width: 16, height: 16)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.042)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.055), lineWidth: 1))
    }
}

struct SavedCard: View {
    let saved: SavedFile
    var onReveal: () -> Void

    var body: some View {
        SettingsCard {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.green.opacity(0.16))
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.green)
                }
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Saved")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(saved.name)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                MiniButton(title: "Reveal", action: onReveal)
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
        }
    }
}

struct NoticeCard: View {
    let icon: String
    let title: String
    let message: String
    let tint: Color
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.opacity(hovering ? 0.18 : 0.10)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(tint.opacity(0.25), lineWidth: 1))
                    .onHover { hovering = $0 }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.22), lineWidth: 1))
    }
}

// MARK: - Footer

struct FooterAboutButton: View {
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "info.circle").font(.system(size: 10.5, weight: .semibold))
                Text("About")
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { hovering = inside }
        }
    }
}

struct FooterQuitButton: View {
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text("Quit")
                Text("⌘Q")
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("q", modifiers: .command)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { hovering = inside }
        }
    }
}

// MARK: - Root content

struct DownloaderContent: View {
    @ObservedObject var model: DownloaderModel
    var onDownload: () -> Void
    var onOpenStremio: () -> Void
    var onOpenFolder: () -> Void
    var onChangeFolder: () -> Void
    var onResetFolder: () -> Void
    var onReveal: () -> Void
    var onAbout: () -> Void
    var onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(model: model)

            if !model.serverOnline {
                NoticeCard(icon: "bolt.horizontal.circle.fill",
                           title: "Streaming server offline",
                           message: "Start Stremio Native and play something. The app reads streams from Stremio's local server on 127.0.0.1:11470.",
                           tint: .red,
                           actionTitle: "Open Stremio",
                           action: onOpenStremio)
                    .padding(.bottom, 14)
            } else if model.torrents.isEmpty {
                NoticeCard(icon: "play.circle.fill",
                           title: "Nothing is playing",
                           message: "Start a stream in Stremio, then refresh this panel.",
                           tint: .orange,
                           actionTitle: "Refresh",
                           action: { model.refreshNow() })
                    .padding(.bottom, 14)
            } else {
                SectionLabel("Stream").padding(.bottom, 6)
                VStack(spacing: 10) {
                    ForEach(model.torrents, id: \.infoHash) { torrent in
                        FileListCard(torrent: torrent, model: model)
                    }
                }
                .padding(.bottom, 12)

                if let target = model.target {
                    let info = displayInfo(target.file)
                    let label = info.code.map { "\($0) — \(info.title)" } ?? info.title
                    let backendName = BackendRules.plan(selected: model.backendID, surgeInstalled: SurgeCLI.isInstalled) == .surge ? "Surge" : "Built-in"
                    PrimaryActionButton(subtitle: "\(label)  ·  via \(backendName)", action: onDownload)
                        .padding(.bottom, 8)
                    SecondaryButton(title: model.copied ? "Copied" : "Copy Stream URL",
                                    icon: model.copied ? "checkmark" : "link",
                                    action: { model.copyURL() })
                        .padding(.bottom, 14)
                }
            }

            if !model.downloads.isEmpty || !model.surgeJobs.isEmpty || model.surgeNotice != nil || model.lastSaved != nil || model.lastError != nil {
                SectionLabel("Downloads").padding(.bottom, 6)
                VStack(spacing: 8) {
                    ForEach(model.downloads) { item in
                        DownloadProgressCard(item: item)
                    }
                    ForEach(model.surgeJobs) { job in
                        SurgeProgressCard(job: job)
                    }
                    if let notice = model.surgeNotice {
                        PendingCard(text: notice)
                    }
                    if let saved = model.lastSaved {
                        SavedCard(saved: saved, onReveal: onReveal)
                    }
                    if let error = model.lastError {
                        NoticeCard(icon: "exclamationmark.triangle.fill",
                                   title: "Download failed",
                                   message: error,
                                   tint: .red)
                    }
                }
                .padding(.bottom, 14)
            }

            SectionLabel("Saving").padding(.bottom, 6)
            SavingCard(model: model, onOpen: onOpenFolder, onChange: onChangeFolder, onReset: onResetFolder)
                .padding(.bottom, 12)

            Divider().opacity(0.5)
            HStack {
                FooterAboutButton(action: onAbout)
                Spacer()
                FooterQuitButton(action: onQuit)
            }
            .padding(.top, 10)
        }
        .padding(16)
        .frame(width: panelWidth)
    }
}

struct DropdownContent: View {
    @ObservedObject var model: DownloaderModel
    var onDownload: () -> Void
    var onOpenStremio: () -> Void
    var onOpenFolder: () -> Void
    var onChangeFolder: () -> Void
    var onResetFolder: () -> Void
    var onReveal: () -> Void
    var onAbout: () -> Void
    var onQuit: () -> Void

    var body: some View {
        DownloaderContent(model: model,
                          onDownload: onDownload,
                          onOpenStremio: onOpenStremio,
                          onOpenFolder: onOpenFolder,
                          onChangeFolder: onChangeFolder,
                          onResetFolder: onResetFolder,
                          onReveal: onReveal,
                          onAbout: onAbout,
                          onQuit: onQuit)
            .background(VisualEffectBackground())
    }
}

// MARK: - Panel and app delegate

final class DropdownPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = DownloaderModel()
    var statusItem: NSStatusItem!
    var panel: DropdownPanel!
    var hosting: NSHostingView<DropdownContent>!
    var isPanelShown = false
    var mouseMonitor: Any?
    var localMonitor: Any?
    var refreshTimer: Timer?
    var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        NSApp.setActivationPolicy(.accessory)
        buildStatusItem()
        buildPanel()
        model.refreshNow()
        model.refreshSurgeJobs()
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.resizePanelIfShown() }
            }
            .store(in: &cancellables)
    }

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "local.stremio-downloader.status"
        statusItem.button?.image = Self.statusIcon()
        statusItem.button?.toolTip = "Stremio Downloader"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.sendAction(on: [.leftMouseUp])
    }

    static func statusIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: NSPoint(x: 9, y: 14.6))
            path.line(to: NSPoint(x: 9, y: 7.8))
            path.move(to: NSPoint(x: 5.7, y: 10.9))
            path.line(to: NSPoint(x: 9, y: 7.6))
            path.line(to: NSPoint(x: 12.3, y: 10.9))
            path.move(to: NSPoint(x: 4.2, y: 4.1))
            path.line(to: NSPoint(x: 13.8, y: 4.1))
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    func buildPanel() {
        let root = DropdownContent(
            model: model,
            onDownload: { [weak self] in self?.model.performSave() },
            onOpenStremio: { [weak self] in self?.closePanel(); self?.model.openStremio() },
            onOpenFolder: { [weak self] in self?.closePanel(); self?.model.openFolder() },
            onChangeFolder: { [weak self] in self?.closePanel(); self?.model.chooseFolder() },
            onResetFolder: { [weak self] in self?.model.resetFolder() },
            onReveal: { [weak self] in self?.closePanel(); self?.model.revealSaved() },
            onAbout: { [weak self] in self?.closePanel(); self?.model.showAbout() },
            onQuit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingView(rootView: root)
        self.hosting = hosting

        panel = DropdownPanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 420),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentView = hosting
    }

    private func panelFrame(height: CGFloat) -> NSRect? {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return nil }
        let vf = screen.visibleFrame
        let width = panelWidth
        var centerX = vf.maxX - 120
        if let frame = statusItem.button?.window?.frame, frame.width > 0, frame.height > 0, frame.minY > 0 {
            centerX = frame.midX
        }
        let x = min(max(vf.minX + 10, centerX - width / 2), vf.maxX - width - 10)
        return NSRect(x: x, y: vf.maxY - height - 8, width: width, height: height)
    }

    private func fittingHeight() -> CGFloat {
        hosting.layoutSubtreeIfNeeded()
        let fitting = hosting.fittingSize
        return fitting.height > 50 ? fitting.height : 420
    }

    @objc func togglePanel() {
        if isPanelShown { closePanel() } else { showPanel() }
    }

    func showPanel() {
        model.refreshAll()
        hosting.layoutSubtreeIfNeeded()
        let height = fittingHeight()
        guard let frame = panelFrame(height: height) else { return }
        panel.setContentSize(NSSize(width: panelWidth, height: height))
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        isPanelShown = true
        installMonitors()
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.isPanelShown, !self.model.surgeJobs.isEmpty else { return }
            self.model.refreshSurgeJobs()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        if reduceMotion {
            panel.alphaValue = 1
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
            panel.makeKey()
        } else {
            panel.alphaValue = 0
            panel.setFrame(frame.offsetBy(dx: 0, dy: 6), display: true)
            panel.orderFrontRegardless()
            panel.makeKey()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }
        }
    }

    func closePanel() {
        guard isPanelShown else { return }
        isPanelShown = false
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let monitor = mouseMonitor { NSEvent.removeMonitor(monitor); mouseMonitor = nil }
        if let monitor = localMonitor { NSEvent.removeMonitor(monitor); localMonitor = nil }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.11
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self = self, !self.isPanelShown else { return }
                self.panel.orderOut(nil)
            })
        }
    }

    func resizePanelIfShown() {
        guard isPanelShown else { return }
        let height = fittingHeight()
        guard abs(height - panel.frame.height) > 0.5, let frame = panelFrame(height: height) else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().setFrame(frame, display: true)
        }
    }

    func installMonitors() {
        if let monitor = mouseMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localMonitor { NSEvent.removeMonitor(monitor) }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePanel()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self else { return event }
            if event.type == .keyDown {
                let modifiers = event.modifierFlags.intersection([.command, .option, .control])
                if modifiers.isEmpty {
                    switch event.keyCode {
                    case 53:
                        self.closePanel()
                        return nil
                    case 125:
                        self.stepSelection(1)
                        return nil
                    case 126:
                        self.stepSelection(-1)
                        return nil
                    case 36, 76:
                        guard self.model.target != nil else { return nil }
                        self.model.performSave()
                        return nil
                    default:
                        break
                    }
                }
                return event
            }
            if event.window !== self.panel && event.window !== self.statusItem.button?.window {
                self.closePanel()
            }
            return event
        }
    }

    func stepSelection(_ delta: Int) {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            model.moveSelection(by: delta)
        }
    }
}

if let previewIndex = CommandLine.arguments.firstIndex(of: "--preview"), previewIndex + 1 < CommandLine.arguments.count {
    let outPath = CommandLine.arguments[previewIndex + 1]
    let lightMode = previewIndex + 2 < CommandLine.arguments.count && CommandLine.arguments[previewIndex + 2] == "light"
    Task { @MainActor in
        let model = DownloaderModel()
        model.refreshNow()
        model.folderPath = DownloaderModel.defaultDownloadsPath
        model.backendID = "surge"
        if let torrent = model.torrents.first, let fifth = torrent.files.first(where: { $0.index == 4 }) {
            model.select(torrent, fifth)
        }
        if let target = model.target {
            let info = displayInfo(target.file)
            let label = info.code.map { "\($0) — \(info.title)" } ?? info.title
            model.surgeJobs.append(SurgeJob(id: "preview", label: label, folderPath: model.folderPath, hint: target.file.name, phase: "downloading", downloaded: 58_200_000, total: target.file.length, speed: 5_400_000))
        }
        let view = DownloaderContent(model: model,
                                     onDownload: {}, onOpenStremio: {},
                                     onOpenFolder: {}, onChangeFolder: {}, onResetFolder: {},
                                     onReveal: {}, onAbout: {}, onQuit: {})
            .background(Color(nsColor: .windowBackgroundColor))
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: lightMode ? .aqua : .darkAqua)
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        let scale: CGFloat = 2
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                      pixelsWide: Int(size.width * scale),
                                      pixelsHigh: Int(size.height * scale),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            rep.size = size
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: outPath))
                print("wrote preview \(outPath) size=\(Int(size.width))x\(Int(size.height)) @2x")
            }
        } else {
            print("render failed")
        }
        exit(0)
    }
    RunLoop.main.run()
}

if let surgeIndex = CommandLine.arguments.firstIndex(of: "--surge-selftest"), surgeIndex + 2 < CommandLine.arguments.count {
    let url = CommandLine.arguments[surgeIndex + 1]
    let output = CommandLine.arguments[surgeIndex + 2]
    switch SurgeCLI.add(url: url, output: output) {
    case .success(let id):
        print("surge_add ok id=\(id)")
        exit(0)
    case .failure(let error):
        print("surge_add failed: \(error.message)")
        exit(1)
    }
}

if CommandLine.arguments.contains("--selftest") {
    print("surge_installed=\(SurgeCLI.isInstalled) surge_running=\(SurgeCLI.serverRunning())")
    guard let torrents = StreamServer.activeTorrents() else {
        print("server=offline")
        exit(1)
    }
    let nav = DownloaderModel()
    nav.refreshNow()
    let startIndex = nav.target?.file.index ?? -1
    nav.moveSelection(by: 1)
    let afterDown = nav.selectedIndex ?? -1
    nav.moveSelection(by: 1)
    nav.moveSelection(by: -1)
    let afterUp = nav.selectedIndex ?? -1
    print("nav start=\(startIndex) down=\(afterDown) up=\(afterUp)")
    print("server=online torrents=\(torrents.count)")
    for torrent in torrents {
        print("hash=\(torrent.infoHash)")
        print("header=\(Formatting.prettyTorrentName(torrent.name)) · \(torrent.files.count) files")
        for file in torrent.files.prefix(6) {
            let info = displayInfo(file)
            print("  [\(file.index)] \(info.code ?? "FILE") — \(info.title)  ·  \(byteText(file.length))")
        }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
