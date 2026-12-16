import Foundation

// MARK: - Models

public struct TorrentFile: Equatable, Sendable {
    public let index: Int
    public let name: String
    public let length: Int64

    public init(index: Int, name: String, length: Int64) {
        self.index = index
        self.name = name
        self.length = length
    }
}

public struct ActiveTorrent: Equatable, Sendable {
    public let infoHash: String
    public let name: String
    public let files: [TorrentFile]
    public let selections: Set<Int>

    public init(infoHash: String, name: String, files: [TorrentFile], selections: Set<Int>) {
        self.infoHash = infoHash
        self.name = name
        self.files = files
        self.selections = selections
    }
}

public struct DisplayInfo: Equatable, Sendable {
    public let code: String?
    public let title: String

    public init(code: String?, title: String) {
        self.code = code
        self.title = title
    }
}

public struct FileTarget: Equatable, Sendable {
    public let torrent: ActiveTorrent
    public let file: TorrentFile

    public init(torrent: ActiveTorrent, file: TorrentFile) {
        self.torrent = torrent
        self.file = file
    }
}

// MARK: - Streaming server stats

public enum StatsParser {
    /// Parses the streaming server's /stats.json. Returns nil for anything that is not
    /// a JSON object; torrents playing right now come first, then by name and info hash.
    public static func parse(text: String) -> [ActiveTorrent]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parse(data)
    }

    public static func parse(_ data: Data) -> [ActiveTorrent]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var torrents: [ActiveTorrent] = []
        for (hash, value) in root {
            guard let info = value as? [String: Any] else { continue }
            let name = info["name"] as? String ?? hash
            let rawFiles = info["files"] as? [[String: Any]] ?? []
            var files: [TorrentFile] = []
            for (index, raw) in rawFiles.enumerated() {
                let filename = raw["name"] as? String ?? "file \(index)"
                let length = (raw["length"] as? NSNumber)?.int64Value ?? 0
                files.append(TorrentFile(index: index, name: filename, length: length))
            }
            let rawSelections = info["selections"] as? [Any] ?? []
            let selections = Set(rawSelections.compactMap { ($0 as? NSNumber)?.intValue })
            torrents.append(ActiveTorrent(infoHash: hash, name: name, files: files, selections: selections))
        }
        return torrents.sorted { a, b in
            let aPlaying = !a.selections.isEmpty
            let bPlaying = !b.selections.isEmpty
            if aPlaying != bPlaying { return aPlaying }
            let an = a.name.lowercased()
            let bn = b.name.lowercased()
            if an != bn { return an < bn }
            return a.infoHash < b.infoHash
        }
    }
}

// MARK: - Names

public enum Formatting {
    public static func prettyTorrentName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        let collapsed = cleaned.split(separator: " ").joined(separator: " ")
        if let range = collapsed.range(of: "S\\d{1,2}(E\\d{1,2})?\\b", options: .regularExpression) {
            let prefix = String(collapsed[..<range.upperBound])
            if prefix.count >= 3 { return prefix }
        }
        return collapsed
    }

    private static let releaseTags: Set<String> = [
        "web", "webrip", "web-dl", "webdl", "bluray", "brrip", "bdrip", "hdrip", "hdtv", "dvdrip",
        "x264", "x265", "h264", "h265", "hevc", "avc", "av1", "xvid", "divx",
        "aac", "ac3", "eac3", "dd", "ddp", "dd5", "dts", "truehd", "atmos",
        "remux", "10bit", "8bit", "hdr", "hdr10", "dv", "proper", "repack", "internal",
        "hmax", "amzn", "nf", "dsnp", "atvp", "hulu", "max", "multi", "dual", "subs", "sub"
    ]

    public static func displayInfo(filename: String) -> DisplayInfo {
        let stem = (filename as NSString).deletingPathExtension
        if let range = stem.range(of: "S\\d{1,2}E\\d{1,2}", options: .regularExpression) {
            let code = String(stem[range])
            let rest = String(stem[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ". -_"))
            let tokens = rest.split(separator: ".").map(String.init)
            var titleTokens: [String] = []
            var i = 0
            while i < tokens.count {
                let lower = tokens[i].lowercased()
                let isResolution = lower.range(of: "^(\\d{3,4}p|[48]k|uhd)$", options: .regularExpression) != nil
                let isCodecSplit = (lower == "h" || lower == "x") && i + 1 < tokens.count && tokens[i + 1].range(of: "^26[45]$", options: .regularExpression) != nil
                if isResolution || isCodecSplit || releaseTags.contains(lower) { break }
                titleTokens.append(tokens[i])
                i += 1
            }
            let title = titleTokens.isEmpty ? code : titleTokens.joined(separator: " ")
            return DisplayInfo(code: code, title: title)
        }
        return DisplayInfo(code: nil, title: stem)
    }
}

// MARK: - Selection

public enum SelectionRules {
    public static func defaultFile(for torrent: ActiveTorrent) -> TorrentFile? {
        if let playing = torrent.selections.sorted().first,
           let file = torrent.files.first(where: { $0.index == playing }) {
            return file
        }
        return torrent.files.first
    }

    public static func target(in torrents: [ActiveTorrent], selectedHash: String?, selectedIndex: Int?) -> FileTarget? {
        guard let first = torrents.first else { return nil }
        if let hash = selectedHash, let index = selectedIndex,
           let torrent = torrents.first(where: { $0.infoHash == hash }),
           let file = torrent.files.first(where: { $0.index == index }) {
            return FileTarget(torrent: torrent, file: file)
        }
        if let file = defaultFile(for: first) { return FileTarget(torrent: first, file: file) }
        return nil
    }

    public static func isSelected(_ torrent: ActiveTorrent, _ file: TorrentFile, in torrents: [ActiveTorrent], selectedHash: String?, selectedIndex: Int?) -> Bool {
        guard let current = target(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex) else { return false }
        return current.torrent.infoHash == torrent.infoHash && current.file.index == file.index
    }

    public static func moved(in torrents: [ActiveTorrent], selectedHash: String?, selectedIndex: Int?, by delta: Int) -> (hash: String, index: Int)? {
        let flat: [(torrent: ActiveTorrent, file: TorrentFile)] = torrents.flatMap { torrent in
            torrent.files.map { (torrent, $0) }
        }
        guard !flat.isEmpty,
              let current = target(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex) else { return nil }
        let position = flat.firstIndex { $0.torrent.infoHash == current.torrent.infoHash && $0.file.index == current.file.index } ?? 0
        let next = min(max(position + delta, 0), flat.count - 1)
        guard next != position else { return nil }
        return (flat[next].torrent.infoHash, flat[next].file.index)
    }

    public static func downloadURL(infoHash: String, fileIndex: Int) -> String {
        "http://127.0.0.1:11470/\(infoHash)/\(fileIndex)?external=1&download=1"
    }
}

// MARK: - Backend

public enum SaveBackend: String, Sendable {
    case surge
    case builtin
}

public enum BackendRules {
    public static let surgeID = "surge"
    public static let builtinID = "builtin"

    public static func initialBackend(saved: String?, surgeInstalled: Bool) -> String {
        if saved == surgeID || saved == builtinID {
            return plan(selected: saved ?? builtinID, surgeInstalled: surgeInstalled) == .surge ? surgeID : builtinID
        }
        return surgeInstalled ? surgeID : builtinID
    }

    public static func plan(selected: String, surgeInstalled: Bool) -> SaveBackend {
        selected == surgeID && surgeInstalled ? .surge : .builtin
    }
}

// MARK: - Persisted startup state

public enum FolderRules {
    public static func initialFolder(saved: String?, defaultFolder: String) -> String {
        guard let saved, !saved.isEmpty else { return defaultFolder }
        return saved
    }
}

public struct StartupState: Equatable, Sendable {
    public let backendID: String
    public let folderPath: String
    public let surgeJobs: [SurgeJob]

    public init(backendID: String, folderPath: String, surgeJobs: [SurgeJob]) {
        self.backendID = backendID
        self.folderPath = folderPath
        self.surgeJobs = surgeJobs
    }
}

public enum StartupRules {
    /// Restores the state that survives a relaunch: the saved backend (normalized),
    /// the saved folder (empty or missing means the default) and tracked Surge jobs
    /// (corrupt data means none).
    public static func restore(backendSaved: String?, folderSaved: String?, jobsData: Data?, surgeInstalled: Bool, defaultFolder: String) -> StartupState {
        let backend = BackendRules.initialBackend(saved: backendSaved, surgeInstalled: surgeInstalled)
        let folder = FolderRules.initialFolder(saved: folderSaved, defaultFolder: defaultFolder)
        let jobs = jobsData.flatMap { try? JSONDecoder().decode([SurgeJob].self, from: $0) } ?? []
        return StartupState(backendID: backend, folderPath: folder, surgeJobs: jobs)
    }
}

// MARK: - Surge

public struct SurgeJob: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let folderPath: String
    public let hint: String
    public var filename: String?
    public var phase: String
    public var downloaded: Int64
    public var total: Int64
    public var speed: Double

    public init(id: String, label: String, folderPath: String, hint: String, filename: String? = nil, phase: String = "queued", downloaded: Int64 = 0, total: Int64 = 0, speed: Double = 0) {
        self.id = id
        self.label = label
        self.folderPath = folderPath
        self.hint = hint
        self.filename = filename
        self.phase = phase
        self.downloaded = downloaded
        self.total = total
        self.speed = speed
    }
}

public struct SurgeListItem: Equatable, Sendable {
    public let id: String
    public let filename: String?
    public let phase: String
    public let status: String
    public let downloaded: Int64
    public let total: Int64
    public let speed: Double

    public init(id: String, filename: String?, phase: String, status: String, downloaded: Int64, total: Int64, speed: Double) {
        self.id = id
        self.filename = filename
        self.phase = phase
        self.status = status
        self.downloaded = downloaded
        self.total = total
        self.speed = speed
    }
}

public enum SurgeAddOutcome: Equatable, Sendable {
    case accepted(id: String)
    case rejected(message: String)
}

public struct SurgeReconciliation: Equatable, Sendable {
    public let remaining: [SurgeJob]
    public let completed: [SurgeJob]
    public let failed: [SurgeJob]

    public init(remaining: [SurgeJob], completed: [SurgeJob], failed: [SurgeJob]) {
        self.remaining = remaining
        self.completed = completed
        self.failed = failed
    }
}

public enum SurgeRules {
    public static func parseAddResponse(stdout: String, stderr: String = "", exitStatus: Int32 = 0) -> SurgeAddOutcome {
        let trimmedError = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = stdout.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .rejected(message: trimmedError.isEmpty ? "Surge did not accept the download (exit \(exitStatus))." : trimmedError)
        }
        if (json["ok"] as? Bool) == true,
           let items = json["items"] as? [[String: Any]],
           let first = items.first,
           let id = first["id"] as? String, !id.isEmpty {
            return .accepted(id: id)
        }
        let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? trimmedError
        return .rejected(message: message.isEmpty ? "Surge did not accept the download (exit \(exitStatus))." : message)
    }

    public static func parseList(_ text: String) -> [SurgeListItem]? {
        guard let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (json["ok"] as? Bool) == true,
              let items = json["items"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let downloaded = Int64((item["downloaded_bytes"] as? String) ?? "") ?? 0
            let total = Int64((item["total_bytes"] as? String) ?? "") ?? 0
            let speed = (item["speed_bytes_per_second"] as? NSNumber)?.doubleValue ?? 0
            return SurgeListItem(id: id,
                                 filename: item["filename"] as? String,
                                 phase: (item["phase"] as? String) ?? "",
                                 status: (item["status"] as? String) ?? "",
                                 downloaded: downloaded,
                                 total: total,
                                 speed: speed)
        }
    }

    public static func reconcile(jobs: [SurgeJob], items: [SurgeListItem]) -> SurgeReconciliation {
        var byID: [String: SurgeListItem] = [:]
        for item in items { byID[item.id] = item }
        var remaining: [SurgeJob] = []
        var completed: [SurgeJob] = []
        var failed: [SurgeJob] = []
        for var job in jobs {
            guard let item = byID[job.id] else { continue }
            job.phase = item.phase
            job.filename = item.filename
            job.downloaded = item.downloaded
            job.total = item.total
            job.speed = item.speed
            if item.phase == "completed" || item.status == "completed" {
                completed.append(job)
            } else if item.phase == "error" || item.phase == "failed" || item.phase == "cancelled" || item.status.contains("error") {
                failed.append(job)
            } else {
                remaining.append(job)
            }
        }
        return SurgeReconciliation(remaining: remaining, completed: completed, failed: failed)
    }
}

public struct SurgePollOutcome: Equatable, Sendable {
    public let jobs: [SurgeJob]
    public let completed: [SurgeJob]
    public let failed: [SurgeJob]

    public init(jobs: [SurgeJob], completed: [SurgeJob], failed: [SurgeJob]) {
        self.jobs = jobs
        self.completed = completed
        self.failed = failed
    }
}

public extension SurgeRules {
    /// Applies a list poll that started when `trackedIDs` were the active jobs to the
    /// current jobs. Jobs added after the poll started are not in `trackedIDs` and stay
    /// in place; tracked jobs that completed, failed or vanished are removed.
    static func applyPoll(trackedIDs: Set<String>, current: [SurgeJob], items: [SurgeListItem]) -> SurgePollOutcome {
        let trackedJobs = current.filter { trackedIDs.contains($0.id) }
        let reconciled = reconcile(jobs: trackedJobs, items: items)
        let remainingIDs = Set(reconciled.remaining.map { $0.id })
        let merged = current.compactMap { job -> SurgeJob? in
            if !trackedIDs.contains(job.id) { return job }
            guard remainingIDs.contains(job.id) else { return nil }
            return reconciled.remaining.first(where: { $0.id == job.id }) ?? job
        }
        return SurgePollOutcome(jobs: merged, completed: reconciled.completed, failed: reconciled.failed)
    }
}

public enum ProgressRules {
    public static func fraction(written: Int64, total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return min(max(Double(written) / Double(total), 0), 1)
    }
}
