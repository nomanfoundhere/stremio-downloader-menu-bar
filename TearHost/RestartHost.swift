import Foundation
import StremioCore
import TearHost

enum RestartAction: Codable, Sendable, Equatable {
    case launch(surgeInstalled: Bool)
    case setBackend(String)
    case chooseFolder(String)
    case resetFolder
    case save
    case surgeAddResult(id: String)
    case surgeAddFailed(message: String)
    case pollStart
    case pollFinish(items: [SurgeItemPayload], existing: [String])
    case corruptStore(backend: String?, folder: String?, jobsJSON: String?)
}

struct RestartReply: Codable, Sendable, Equatable {
    let backendID: String
    let plan: String
    let surgeInstalled: Bool
    let folderPath: String
    let hasCustomFolder: Bool
    let surgeJobIDs: [String]
    let surgeJobFolders: [String]
    let surgeJobPhases: [String]
    let pendingFolders: [String]
    let notice: String?
    let lastSaved: String?
    let lastError: String?
    let inAppCount: Int
    let pollInFlight: Bool
    let pollTrackedIDs: [String]
    let storeBackend: String?
    let storeFolder: String?
    let storeJobsJSON: String?
    let targetHint: String?
    let targetLabel: String?
}

/// The implicit state of Stremio Downloader: what UserDefaults keeps across a relaunch
/// (backend, folder, tracked Surge jobs), what a fresh launch drops (pending submissions,
/// notices, in-app downloads, an in-flight list poll), and the snapshot a Surge list poll
/// took when it started while new jobs were added.
final class RestartApp: TearHostApp, @unchecked Sendable {
    typealias Action = RestartAction
    typealias Reply = RestartReply
    typealias Snap = JSONValue

    private struct Pending {
        let label: String
        let hint: String
        let folderPath: String
    }

    private let lock = NSLock()
    private let torrents: [ActiveTorrent]
    private let defaultFolder = "/Users/test/Downloads"

    // Persistent store (UserDefaults equivalents).
    private var storeBackend: String?
    private var storeFolder: String?
    private var storeJobsData: Data?

    // Runtime state of the current launch.
    private var surgeInstalled = true
    private var backendID = BackendRules.builtinID
    private var folderPath: String
    private var surgeJobs: [SurgeJob] = []
    private var pending: [Pending] = []
    private var notice: String?
    private var lastSaved: String?
    private var lastError: String?
    private var inAppCount = 0
    private var pollTracked: Set<String>?

    init(ctx: HostCtx) {
        _ = ctx
        torrents = StatsParser.parse(text: Fixtures.statsJSON("pack") ?? "{}") ?? []
        folderPath = defaultFolder
        restoreRuntime()
    }

    private func restoreRuntime() {
        let restored = StartupRules.restore(backendSaved: storeBackend,
                                            folderSaved: storeFolder,
                                            jobsData: storeJobsData,
                                            surgeInstalled: surgeInstalled,
                                            defaultFolder: defaultFolder)
        backendID = restored.backendID
        folderPath = restored.folderPath
        surgeJobs = restored.surgeJobs
        pending = []
        notice = nil
        lastSaved = nil
        lastError = nil
        inAppCount = 0
        pollTracked = nil
    }

    private func persistJobs() {
        storeJobsData = try? JSONEncoder().encode(surgeJobs)
    }

    private func makeReply() -> RestartReply {
        let target = SelectionRules.target(in: torrents, selectedHash: nil, selectedIndex: nil)
        let label: String? = target.map { item in
            let info = Formatting.displayInfo(filename: item.file.name)
            return info.code.map { "\($0) — \(info.title)" } ?? info.title
        }
        return RestartReply(
            backendID: backendID,
            plan: BackendRules.plan(selected: backendID, surgeInstalled: surgeInstalled).rawValue,
            surgeInstalled: surgeInstalled,
            folderPath: folderPath,
            hasCustomFolder: folderPath != defaultFolder,
            surgeJobIDs: surgeJobs.map { $0.id },
            surgeJobFolders: surgeJobs.map { $0.folderPath },
            surgeJobPhases: surgeJobs.map { $0.phase },
            pendingFolders: pending.map { $0.folderPath },
            notice: notice,
            lastSaved: lastSaved,
            lastError: lastError,
            inAppCount: inAppCount,
            pollInFlight: pollTracked != nil,
            pollTrackedIDs: pollTracked.map { Array($0).sorted() } ?? [],
            storeBackend: storeBackend,
            storeFolder: storeFolder,
            storeJobsJSON: storeJobsData.flatMap { String(data: $0, encoding: .utf8) },
            targetHint: target?.file.name,
            targetLabel: label
        )
    }

    func current() -> RestartReply {
        lock.lock()
        defer { lock.unlock() }
        return makeReply()
    }

    func act(_ action: RestartAction, ctx: HostCtx) throws -> RestartReply {
        lock.lock()
        defer { lock.unlock() }
        guard let target = SelectionRules.target(in: torrents, selectedHash: nil, selectedIndex: nil) else {
            return makeReply()
        }
        let info = Formatting.displayInfo(filename: target.file.name)
        let label = info.code.map { "\($0) — \(info.title)" } ?? info.title
        let hint = target.file.name

        switch action {
        case .launch(let installed):
            surgeInstalled = installed
            restoreRuntime()
        case .setBackend(let id):
            if id == BackendRules.surgeID || id == BackendRules.builtinID {
                backendID = id
                storeBackend = id
            }
        case .chooseFolder(let path):
            if !path.isEmpty {
                folderPath = path
                storeFolder = path
            }
        case .resetFolder:
            folderPath = defaultFolder
            storeFolder = nil
        case .save:
            lastSaved = nil
            lastError = nil
            switch BackendRules.plan(selected: backendID, surgeInstalled: surgeInstalled) {
            case .surge:
                notice = "Sending \(label) to Surge…"
                pending.append(Pending(label: label, hint: hint, folderPath: folderPath))
            case .builtin:
                inAppCount += 1
            }
        case .surgeAddResult(let id):
            guard !pending.isEmpty else { break }
            let submission = pending.removeFirst()
            notice = nil
            if !surgeJobs.contains(where: { $0.id == id }) {
                surgeJobs.append(SurgeJob(id: id, label: submission.label, folderPath: submission.folderPath, hint: submission.hint))
                persistJobs()
            }
        case .surgeAddFailed(let message):
            guard !pending.isEmpty else { break }
            pending.removeFirst()
            notice = nil
            lastSaved = nil
            lastError = message
        case .pollStart:
            guard pollTracked == nil, !surgeJobs.isEmpty else { break }
            pollTracked = Set(surgeJobs.map { $0.id })
        case .pollFinish(let items, let existing):
            guard let tracked = pollTracked else { break }
            pollTracked = nil
            let outcome = SurgeRules.applyPoll(trackedIDs: tracked, current: surgeJobs, items: items.map { $0.item })
            let existingSet = Set(existing)
            for job in outcome.completed {
                let name = job.filename ?? job.hint
                let path = job.folderPath + "/" + name
                if existingSet.contains(path) {
                    lastSaved = path
                    lastError = nil
                }
            }
            if let failed = outcome.failed.last {
                lastError = "Surge could not finish \(failed.label)."
                lastSaved = nil
            }
            if outcome.jobs != surgeJobs {
                surgeJobs = outcome.jobs
                persistJobs()
            }
        case .corruptStore(let backend, let folder, let jobsJSON):
            storeBackend = backend
            storeFolder = folder
            storeJobsData = jobsJSON?.data(using: .utf8)
        }
        return makeReply()
    }

    func observe(ctx: HostCtx) -> JSONValue? {
        let snap = current()
        return .object([
            "backendID": .string(snap.backendID),
            "folderPath": .string(snap.folderPath),
            "jobs": .number(Double(snap.surgeJobIDs.count)),
            "pending": .number(Double(snap.pendingFolders.count)),
            "pollInFlight": .bool(snap.pollInFlight),
        ])
    }
}
