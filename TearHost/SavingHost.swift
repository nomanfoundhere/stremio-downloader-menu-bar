import Foundation
import StremioCore
import TearHost

struct SurgeItemPayload: Codable, Sendable, Equatable {
    let id: String
    let filename: String?
    let phase: String
    let status: String
    let downloaded: Int64
    let total: Int64
    let speed: Double

    var item: SurgeListItem {
        SurgeListItem(id: id, filename: filename, phase: phase, status: status, downloaded: downloaded, total: total, speed: speed)
    }
}

enum SavingAction: Codable, Sendable, Equatable {
    case setBackend(String)
    case setSurgeInstalled(Bool)
    case save
    case surgeAddResult(id: String)
    case surgeAddFailed(message: String)
    case surgeList(items: [SurgeItemPayload], existing: [String])
    case inAppProgress(id: Int, written: Int64, total: Int64)
    case inAppFinish(id: Int, fileExists: Bool)
    case chooseFolder(String)
    case resetFolder
    case copyURL
}

struct SavingReply: Codable, Sendable, Equatable {
    let backendID: String
    let plan: String
    let surgeInstalled: Bool
    let folderPath: String
    let hasCustomFolder: Bool
    let inAppIDs: [Int]
    let inAppFractions: [Double]
    let inAppFolders: [String]
    let surgeJobIDs: [String]
    let surgeJobFolders: [String]
    let surgeJobPhases: [String]
    let surgeNotice: String?
    let pendingFolders: [String]
    let lastSaved: String?
    let lastError: String?
    let copiedURL: String?
    let targetHash: String?
    let targetIndex: Int?
    let targetHint: String?
    let targetLabel: String?
}

/// The saving flow of Stremio Downloader over the real StremioCore rules: backend choice,
/// folder capture at submit time, Surge add receipts, Surge list reconciliation and the
/// in-app download lifecycle.
final class SavingApp: TearHostApp, @unchecked Sendable {
    typealias Action = SavingAction
    typealias Reply = SavingReply
    typealias Snap = JSONValue

    private struct InApp {
        let id: Int
        let label: String
        let hint: String
        let folderPath: String
        var written: Int64
        var total: Int64
    }

    private struct Pending {
        let label: String
        let hint: String
        let folderPath: String
    }

    private let lock = NSLock()
    private let torrents: [ActiveTorrent]
    private let defaultFolder = "/Users/test/Downloads"
    private var backendID: String
    private var surgeInstalled = true
    private var folderPath: String
    private var inApp: [InApp] = []
    private var nextInAppID = 1
    private var surgeNotice: String?
    private var pending: [Pending] = []
    private var surgeJobs: [SurgeJob] = []
    private var lastSaved: String?
    private var lastError: String?
    private var copiedURL: String?

    init(ctx: HostCtx) {
        _ = ctx
        torrents = StatsParser.parse(text: Fixtures.statsJSON("pack") ?? "{}") ?? []
        backendID = BackendRules.initialBackend(saved: nil, surgeInstalled: true)
        folderPath = defaultFolder
    }

    private func makeReply() -> SavingReply {
        let target = SelectionRules.target(in: torrents, selectedHash: nil, selectedIndex: nil)
        let label: String? = target.map { item in
            let info = Formatting.displayInfo(filename: item.file.name)
            return info.code.map { "\($0) — \(info.title)" } ?? info.title
        }
        return SavingReply(
            backendID: backendID,
            plan: BackendRules.plan(selected: backendID, surgeInstalled: surgeInstalled).rawValue,
            surgeInstalled: surgeInstalled,
            folderPath: folderPath,
            hasCustomFolder: folderPath != defaultFolder,
            inAppIDs: inApp.map { $0.id },
            inAppFractions: inApp.map { ProgressRules.fraction(written: $0.written, total: $0.total) },
            inAppFolders: inApp.map { $0.folderPath },
            surgeJobIDs: surgeJobs.map { $0.id },
            surgeJobFolders: surgeJobs.map { $0.folderPath },
            surgeJobPhases: surgeJobs.map { $0.phase },
            surgeNotice: surgeNotice,
            pendingFolders: pending.map { $0.folderPath },
            lastSaved: lastSaved,
            lastError: lastError,
            copiedURL: copiedURL,
            targetHash: target?.torrent.infoHash,
            targetIndex: target?.file.index,
            targetHint: target?.file.name,
            targetLabel: label
        )
    }

    func current() -> SavingReply {
        lock.lock()
        defer { lock.unlock() }
        return makeReply()
    }

    func act(_ action: SavingAction, ctx: HostCtx) throws -> SavingReply {
        lock.lock()
        defer { lock.unlock() }
        guard let target = SelectionRules.target(in: torrents, selectedHash: nil, selectedIndex: nil) else {
            return makeReply()
        }
        let info = Formatting.displayInfo(filename: target.file.name)
        let label = info.code.map { "\($0) — \(info.title)" } ?? info.title
        let hint = target.file.name

        switch action {
        case .setBackend(let id):
            if id == BackendRules.surgeID || id == BackendRules.builtinID {
                backendID = id
            }
        case .setSurgeInstalled(let installed):
            surgeInstalled = installed
        case .save:
            lastSaved = nil
            lastError = nil
            switch BackendRules.plan(selected: backendID, surgeInstalled: surgeInstalled) {
            case .surge:
                surgeNotice = "Sending \(label) to Surge…"
                pending.append(Pending(label: label, hint: hint, folderPath: folderPath))
            case .builtin:
                inApp.append(InApp(id: nextInAppID, label: label, hint: hint, folderPath: folderPath, written: 0, total: 0))
                nextInAppID += 1
            }
        case .surgeAddResult(let id):
            guard !pending.isEmpty else { break }
            let submission = pending.removeFirst()
            surgeNotice = nil
            if !surgeJobs.contains(where: { $0.id == id }) {
                surgeJobs.append(SurgeJob(id: id, label: submission.label, folderPath: submission.folderPath, hint: submission.hint))
            }
        case .surgeAddFailed(let message):
            guard !pending.isEmpty else { break }
            pending.removeFirst()
            surgeNotice = nil
            lastSaved = nil
            lastError = message
        case .surgeList(let items, let existing):
            let result = SurgeRules.reconcile(jobs: surgeJobs, items: items.map { $0.item })
            let existingSet = Set(existing)
            for job in result.completed {
                let name = job.filename ?? job.hint
                let path = job.folderPath + "/" + name
                if existingSet.contains(path) {
                    lastSaved = path
                    lastError = nil
                }
            }
            if let failed = result.failed.last {
                lastError = "Surge could not finish \(failed.label)."
                lastSaved = nil
            }
            surgeJobs = result.remaining
        case .inAppProgress(let id, let written, let total):
            if let index = inApp.firstIndex(where: { $0.id == id }) {
                inApp[index].written = written
                inApp[index].total = total
            }
        case .inAppFinish(let id, let fileExists):
            guard let index = inApp.firstIndex(where: { $0.id == id }) else { break }
            let entry = inApp.remove(at: index)
            if fileExists {
                lastSaved = entry.folderPath + "/" + entry.hint
                lastError = nil
            } else {
                lastSaved = nil
                lastError = "Could not save the file."
            }
        case .chooseFolder(let path):
            if !path.isEmpty { folderPath = path }
        case .resetFolder:
            folderPath = defaultFolder
        case .copyURL:
            copiedURL = SelectionRules.downloadURL(infoHash: target.torrent.infoHash, fileIndex: target.file.index)
        }
        return makeReply()
    }

    func observe(ctx: HostCtx) -> JSONValue? {
        let snap = current()
        return .object([
            "backendID": .string(snap.backendID),
            "plan": .string(snap.plan),
            "folderPath": .string(snap.folderPath),
            "inApp": .number(Double(snap.inAppIDs.count)),
            "surgeJobs": .number(Double(snap.surgeJobIDs.count)),
            "pending": .number(Double(snap.pendingFolders.count)),
        ])
    }
}
