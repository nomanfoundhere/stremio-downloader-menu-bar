import Foundation
import StremioCore
import TearHost

struct RestartProbe: Sendable {
    var before: RestartReply?
    var action: RestartAction?
    var issued = 0
}

struct RestartTest: TearTest {
    typealias State = RestartProbe
    typealias Action = RestartAction

    func info() -> TestInfo {
        TestInfo(
            id: "restart",
            description: "persisted backend/folder/jobs across relaunch, transient state dropped on launch, and a Surge list poll overlapping a new submission",
            maxSteps: 14,
            hosts: ["restart"]
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["restart": AnyTearHost(RestartApp.self)]
    }

    func state() -> RestartProbe { RestartProbe() }

    func choices(_ w: World<RestartProbe>) -> [Choice<RestartAction>] {
        let app = w.app("restart", RestartApp.self).current()
        var out: [Choice<RestartAction>] = [
            .exact(.save, weight: 3),
            .exact(.setBackend(BackendRules.surgeID)),
            .exact(.setBackend(BackendRules.builtinID)),
            .exact(.setBackend("bogus")),
            .exact(.chooseFolder("/Users/test/Movies")),
            .exact(.chooseFolder("/Users/test/TV Shows")),
            .exact(.resetFolder),
            .exact(.launch(surgeInstalled: true), weight: 2),
            .exact(.launch(surgeInstalled: false)),
            .exact(.corruptStore(backend: "bogus", folder: "", jobsJSON: "{not json")),
            .exact(.corruptStore(backend: BackendRules.surgeID, folder: "/Users/test/FromStore", jobsJSON: nil)),
            .exact(.pollFinish(items: [], existing: [])),
        ]
        if !app.pendingFolders.isEmpty {
            out.append(.exact(.surgeAddResult(id: "job-\(w.state.issued)"), weight: 2))
            out.append(.exact(.surgeAddFailed(message: "surge said no")))
            out.append(.exact(.save, weight: 2))
        }
        if !app.pollInFlight && !app.surgeJobIDs.isEmpty {
            out.append(.exact(.pollStart, weight: 2))
        }
        if app.pollInFlight, let jobID = app.surgeJobIDs.first, let folder = app.surgeJobFolders.first {
            let name = "done.mkv"
            let done = SurgeItemPayload(id: jobID, filename: name, phase: "completed", status: "completed", downloaded: 100, total: 100, speed: 0)
            out.append(.exact(.pollFinish(items: [done], existing: [folder + "/" + name]), weight: 2))
            out.append(.exact(.pollFinish(items: [done], existing: [])))
            let downloading = SurgeItemPayload(id: jobID, filename: name, phase: "downloading", status: "downloading", downloaded: 50, total: 100, speed: 10)
            out.append(.exact(.pollFinish(items: [downloading], existing: []), weight: 2))
            let errored = SurgeItemPayload(id: jobID, filename: name, phase: "error", status: "error", downloaded: 50, total: 100, speed: 0)
            out.append(.exact(.pollFinish(items: [errored], existing: [])))
            out.append(.exact(.pollFinish(items: [], existing: [])))
            let other = SurgeItemPayload(id: "other-job", filename: "other.mkv", phase: "downloading", status: "downloading", downloaded: 1, total: 2, speed: 0)
            out.append(.exact(.pollFinish(items: [other], existing: [])))
        }
        return out
    }

    func act(_ w: inout World<RestartProbe>, _ action: RestartAction) throws {
        let app = w.app("restart", RestartApp.self)
        w.state.before = app.current()
        w.state.action = action
        if case .surgeAddResult = action { w.state.issued += 1 }
        _ = w.send("restart", action)
    }

    func reply(_ w: inout World<RestartProbe>, _ sent: Sent, _ reply: JSONValue) throws {
        guard let before = w.state.before, let action = w.state.action else { return }
        let after = try decodeJSON(reply, as: RestartReply.self)

        switch action {
        case .launch(let installed):
            // Backend restore: valid saved value wins when available, invalid or missing falls back.
            try assert(after.backendID == BackendRules.surgeID || after.backendID == BackendRules.builtinID, "launch-backend-valid")
            if !installed {
                try assert(after.backendID == BackendRules.builtinID, "launch-no-surge-falls-back")
            } else if before.storeBackend == BackendRules.builtinID {
                try assert(after.backendID == BackendRules.builtinID, "launch-keeps-saved-builtin")
            } else {
                try assert(after.backendID == BackendRules.surgeID, "launch-defaults-to-surge-when-available",
                           "saved backend \(before.storeBackend ?? "nil") restored as \(after.backendID)")
            }
            // Folder restore: non-empty saved path wins, empty or missing means default.
            if let saved = before.storeFolder, !saved.isEmpty {
                try assert(after.folderPath == saved, "launch-restores-folder")
            } else {
                try assert(after.folderPath == "/Users/test/Downloads", "launch-default-folder")
            }
            // Tracked jobs survive a relaunch; corrupt stored JSON loads as none.
            let stored = before.storeJobsJSON.flatMap { try? JSONDecoder().decode([SurgeJob].self, from: Data($0.utf8)) } ?? []
            try assert(after.surgeJobIDs == stored.map { $0.id }, "launch-restores-jobs",
                       "restored \(after.surgeJobIDs) from \(before.storeJobsJSON ?? "nil")")
            // Transient state is dropped by a fresh launch.
            try assert(after.pendingFolders.isEmpty && after.notice == nil, "launch-drops-pending")
            try assert(after.lastSaved == nil && after.lastError == nil && after.inAppCount == 0, "launch-drops-transient-status")
            try assert(!after.pollInFlight && after.pollTrackedIDs.isEmpty, "launch-drops-inflight-poll")

        case .setBackend(let id):
            if id == BackendRules.surgeID || id == BackendRules.builtinID {
                try assert(after.backendID == id && after.storeBackend == id, "set-backend-persists")
            } else {
                try assert(after.backendID == before.backendID && after.storeBackend == before.storeBackend, "invalid-backend-ignored")
            }

        case .chooseFolder(let path):
            try assert(after.folderPath == path && after.storeFolder == path, "choose-folder-persists")

        case .resetFolder:
            try assert(after.folderPath == "/Users/test/Downloads" && after.storeFolder == nil && !after.hasCustomFolder, "reset-folder-clears-store")

        case .save:
            if before.plan == BackendRules.surgeID {
                try assert(after.inAppCount == before.inAppCount, "surge-save-no-inapp")
                try assert(after.pendingFolders == before.pendingFolders + [before.folderPath], "surge-save-pends")
                try assert(after.notice != nil, "surge-save-notice")
            } else {
                try assert(after.pendingFolders == before.pendingFolders, "builtin-save-no-pending")
                try assert(after.inAppCount == before.inAppCount + 1, "builtin-save-counts-inapp")
            }
            try assert(after.lastSaved == nil && after.lastError == nil, "save-clears-status")

        case .surgeAddResult(let id):
            if !before.pendingFolders.isEmpty {
                try assert(after.pendingFolders == Array(before.pendingFolders.dropFirst()), "add-result-clears-pending")
                try assert(after.notice == nil, "add-result-clears-notice")
                if before.surgeJobIDs.contains(id) {
                    try assert(after.surgeJobIDs == before.surgeJobIDs, "add-result-dedupes")
                } else {
                    try assert(after.surgeJobIDs == before.surgeJobIDs + [id], "add-result-tracks-job")
                    try assert(after.surgeJobFolders.last == before.pendingFolders.first, "add-result-keeps-submit-folder")
                    let stored = after.storeJobsJSON.flatMap { try? JSONDecoder().decode([SurgeJob].self, from: Data($0.utf8)) } ?? []
                    try assert(stored.map { $0.id } == after.surgeJobIDs, "add-result-persists-jobs")
                }
            }

        case .surgeAddFailed:
            if !before.pendingFolders.isEmpty {
                try assert(after.pendingFolders == Array(before.pendingFolders.dropFirst()), "add-fail-clears-pending")
                try assert(after.lastSaved == nil && after.lastError != nil && after.notice == nil, "add-fail-sets-error")
            }

        case .pollStart:
            if !before.pollInFlight {
                try assert(after.pollInFlight, "poll-start-snapshots")
                try assert(after.pollTrackedIDs == before.surgeJobIDs.sorted(), "poll-start-tracks-current-jobs")
                try assert(after.surgeJobIDs == before.surgeJobIDs, "poll-start-keeps-jobs")
            }

        case .pollFinish(let items, let existing):
            guard before.pollInFlight else {
                try assert(after.surgeJobIDs == before.surgeJobIDs && after.pendingFolders == before.pendingFolders, "poll-without-start-ignored")
                try assert(after.lastSaved == before.lastSaved && after.lastError == before.lastError, "poll-without-start-keeps-status")
                return
            }
            try assert(!after.pollInFlight, "poll-finish-clears-snapshot")
            let tracked = Set(before.pollTrackedIDs)
            // Jobs added after the poll started must survive a list response that doesn't know them.
            for id in before.surgeJobIDs where !tracked.contains(id) {
                try assert(after.surgeJobIDs.contains(id), "untracked-job-survives-poll",
                           "job \(id) added during the poll vanished")
            }
            for item in items where tracked.contains(item.id) {
                if item.phase == "completed" || item.status == "completed" {
                    try assert(!after.surgeJobIDs.contains(item.id), "poll-completed-removed")
                    if let idx = before.surgeJobIDs.firstIndex(of: item.id) {
                        let path = before.surgeJobFolders[idx] + "/" + (item.filename ?? "")
                        if existing.contains(path) {
                            try assert(after.lastSaved == path && after.lastError == nil, "poll-completed-existing-saved")
                        }
                    }
                } else if item.phase == "error" || item.phase == "failed" || item.phase == "cancelled" {
                    try assert(!after.surgeJobIDs.contains(item.id), "poll-failed-removed")
                    try assert(after.lastError != nil && after.lastSaved == nil, "poll-failed-sets-error")
                } else {
                    try assert(after.surgeJobIDs.contains(item.id), "poll-active-kept")
                    let newIndex = after.surgeJobIDs.firstIndex(of: item.id)!
                    try assert(after.surgeJobPhases[newIndex] == item.phase, "poll-active-phase")
                }
            }
            for id in before.surgeJobIDs where tracked.contains(id) && !items.contains(where: { $0.id == id }) {
                try assert(!after.surgeJobIDs.contains(id), "poll-missing-removed")
            }
            let stored = after.storeJobsJSON.flatMap { try? JSONDecoder().decode([SurgeJob].self, from: Data($0.utf8)) } ?? []
            try assert(stored.map { $0.id } == after.surgeJobIDs, "poll-persists-jobs")

        case .corruptStore:
            try assert(after.surgeJobIDs == before.surgeJobIDs && after.backendID == before.backendID && after.folderPath == before.folderPath, "store-change-waits-for-launch")
            try assert(after.storeBackend == {
                if case .corruptStore(let b, _, _) = action { return b } else { return before.storeBackend }
            }(), "store-backend-written")
        }
    }

    func check(_ w: World<RestartProbe>) throws {
        let app = w.app("restart", RestartApp.self).current()
        try assert(app.backendID == BackendRules.surgeID || app.backendID == BackendRules.builtinID, "backend-valid")
        try assert(!(app.lastSaved != nil && app.lastError != nil), "never-both-saved-and-error")
        try assert(Set(app.surgeJobIDs).count == app.surgeJobIDs.count, "jobs-unique")
        if !app.surgeInstalled {
            try assert(app.plan == BackendRules.builtinID, "no-surge-means-builtin")
        }
        if app.pollInFlight {
            for id in app.pollTrackedIDs {
                try assert(app.surgeJobIDs.contains(id), "poll-tracked-jobs-exist")
            }
            try assert(!app.pollTrackedIDs.isEmpty, "poll-has-tracked-jobs")
        } else {
            try assert(app.pollTrackedIDs.isEmpty, "no-poll-no-tracked")
        }
        if app.notice != nil {
            try assert(!app.pendingFolders.isEmpty, "notice-implies-pending")
        }
    }
}
