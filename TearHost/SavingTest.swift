import Foundation
import StremioCore
import TearHost

struct SavingProbe: Sendable {
    var before: SavingReply?
    var action: SavingAction?
    var issued = 0
}

struct SavingTest: TearTest {
    typealias State = SavingProbe
    typealias Action = SavingAction

    func info() -> TestInfo {
        TestInfo(
            id: "saving",
            description: "backend choice, folder capture, Surge add receipts, Surge list reconciliation and in-app downloads",
            maxSteps: 14,
            hosts: ["saving"]
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["saving": AnyTearHost(SavingApp.self)]
    }

    func state() -> SavingProbe { SavingProbe() }

    func choices(_ w: World<SavingProbe>) -> [Choice<SavingAction>] {
        let app = w.app("saving", SavingApp.self).current()
        var out: [Choice<SavingAction>] = [
            .exact(.save, weight: 3),
            .exact(.setBackend(BackendRules.surgeID)),
            .exact(.setBackend(BackendRules.builtinID)),
            .exact(.setBackend("bogus")),
            .exact(.setSurgeInstalled(true)),
            .exact(.setSurgeInstalled(false)),
            .exact(.chooseFolder("/Users/test/Movies")),
            .exact(.chooseFolder("/Users/test/TV Shows")),
            .exact(.resetFolder),
            .exact(.copyURL),
        ]
        if !app.pendingFolders.isEmpty {
            out.append(.exact(.surgeAddResult(id: "job-\(w.state.issued)"), weight: 2))
            out.append(.exact(.surgeAddFailed(message: "surge said no")))
            out.append(.exact(.save, weight: 2))
        }
        if let jobID = app.surgeJobIDs.first, let folder = app.surgeJobFolders.first {
            let name = "done.mkv"
            let done = SurgeItemPayload(id: jobID, filename: name, phase: "completed", status: "completed", downloaded: 100, total: 100, speed: 0)
            out.append(.exact(.surgeList(items: [done], existing: [folder + "/" + name]), weight: 2))
            out.append(.exact(.surgeList(items: [done], existing: [])))
            let downloading = SurgeItemPayload(id: jobID, filename: name, phase: "downloading", status: "downloading", downloaded: 50, total: 100, speed: 10)
            out.append(.exact(.surgeList(items: [downloading], existing: []), weight: 2))
            let errored = SurgeItemPayload(id: jobID, filename: name, phase: "error", status: "error", downloaded: 50, total: 100, speed: 0)
            out.append(.exact(.surgeList(items: [errored], existing: [])))
            out.append(.exact(.surgeList(items: [], existing: [])))
            let other = SurgeItemPayload(id: "other-job", filename: "other.mkv", phase: "downloading", status: "downloading", downloaded: 1, total: 2, speed: 0)
            out.append(.exact(.surgeList(items: [other], existing: [])))
        }
        if let id = app.inAppIDs.first {
            out.append(.exact(.inAppProgress(id: id, written: 40, total: 100), weight: 2))
            out.append(.exact(.inAppProgress(id: id, written: 150, total: 100)))
            out.append(.exact(.inAppProgress(id: id, written: 40, total: 0)))
            out.append(.exact(.inAppFinish(id: id, fileExists: true), weight: 2))
            out.append(.exact(.inAppFinish(id: id, fileExists: false)))
        }
        return out
    }

    func act(_ w: inout World<SavingProbe>, _ action: SavingAction) throws {
        let app = w.app("saving", SavingApp.self)
        w.state.before = app.current()
        w.state.action = action
        if case .surgeAddResult = action { w.state.issued += 1 }
        _ = w.send("saving", action)
    }

    func reply(_ w: inout World<SavingProbe>, _ sent: Sent, _ reply: JSONValue) throws {
        guard let before = w.state.before, let action = w.state.action else { return }
        let after = try decodeJSON(reply, as: SavingReply.self)

        switch action {
        case .save:
            try assert(after.plan == before.plan, "save-uses-current-plan")
            if before.plan == BackendRules.surgeID {
                try assert(after.inAppIDs == before.inAppIDs, "surge-save-no-inapp-job")
                try assert(after.pendingFolders == before.pendingFolders + [before.folderPath], "surge-save-pends-with-folder")
                try assert(after.surgeNotice != nil, "surge-save-shows-notice")
            } else {
                try assert(after.pendingFolders == before.pendingFolders, "builtin-save-no-surge-pending")
                try assert(after.inAppIDs.count == before.inAppIDs.count + 1, "builtin-save-adds-inapp-job")
                try assert(after.inAppFolders.last == before.folderPath, "builtin-save-captures-folder")
                try assert(after.surgeNotice == before.surgeNotice, "builtin-save-keeps-notice")
            }
            try assert(after.lastSaved == nil && after.lastError == nil, "save-clears-status")

        case .surgeAddResult(let id):
            if !before.pendingFolders.isEmpty {
                try assert(after.pendingFolders == Array(before.pendingFolders.dropFirst()), "surge-result-clears-pending")
                try assert(after.surgeNotice == nil, "surge-result-clears-notice")
                if before.surgeJobIDs.contains(id) {
                    try assert(after.surgeJobIDs == before.surgeJobIDs, "surge-result-dedupes")
                } else {
                    try assert(after.surgeJobIDs == before.surgeJobIDs + [id], "surge-result-tracks-job")
                    try assert(after.surgeJobFolders.last == before.pendingFolders.first, "surge-job-keeps-submit-folder",
                               "job folder \(after.surgeJobFolders.last ?? "nil") vs submitted \(before.pendingFolders.first ?? "nil")")
                    try assert(after.surgeJobPhases.last == "queued", "surge-job-starts-queued")
                }
            }

        case .surgeAddFailed:
            if !before.pendingFolders.isEmpty {
                try assert(after.pendingFolders == Array(before.pendingFolders.dropFirst()), "surge-fail-clears-pending")
                try assert(after.lastError != nil && after.lastSaved == nil, "surge-fail-sets-error")
            }

        case .surgeList(let items, let existing):
            for item in items where item.phase == "completed" || item.status == "completed" {
                if let idx = before.surgeJobIDs.firstIndex(of: item.id) {
                    let folder = before.surgeJobFolders[idx]
                    let path = folder + "/" + (item.filename ?? "")
                    try assert(!after.surgeJobIDs.contains(item.id), "completed-job-removed")
                    if existing.contains(path) {
                        try assert(after.lastSaved == path && after.lastError == nil, "completed-existing-sets-saved")
                    }
                }
            }
            for item in items where item.phase == "error" || item.phase == "failed" || item.phase == "cancelled" || item.status.contains("error") {
                if before.surgeJobIDs.contains(item.id) {
                    try assert(!after.surgeJobIDs.contains(item.id), "failed-job-removed")
                    try assert(after.lastError != nil && after.lastSaved == nil, "failed-job-sets-error")
                }
            }
            for id in before.surgeJobIDs where !items.contains(where: { $0.id == id }) {
                try assert(!after.surgeJobIDs.contains(id), "missing-job-removed")
            }
            for item in items where item.phase == "downloading" || item.phase == "queued" {
                if before.surgeJobIDs.contains(item.id) {
                    try assert(after.surgeJobIDs.contains(item.id), "active-job-kept")
                    let newIndex = after.surgeJobIDs.firstIndex(of: item.id)!
                    try assert(after.surgeJobPhases[newIndex] == item.phase, "active-job-phase-updated")
                }
            }
            for id in after.surgeJobIDs where !before.surgeJobIDs.contains(id) {
                try assert(false, "surge-list-never-adds-jobs", "job \(id) appeared from a list poll")
            }

        case .inAppProgress(let id, let written, let total):
            if let idx = before.inAppIDs.firstIndex(of: id) {
                let expected = ProgressRules.fraction(written: written, total: total)
                try assert(abs(after.inAppFractions[idx] - expected) < 1e-9, "inapp-progress-fraction",
                           "fraction \(after.inAppFractions[idx]) expected \(expected)")
            }

        case .inAppFinish(let id, let exists):
            if let idx = before.inAppIDs.firstIndex(of: id) {
                try assert(after.inAppIDs == before.inAppIDs.filter { $0 != id }, "inapp-finish-removes-job")
                if exists, let hint = before.targetHint {
                    let path = before.inAppFolders[idx] + "/" + hint
                    try assert(after.lastSaved == path && after.lastError == nil, "inapp-finish-existing-saved")
                } else if !exists {
                    try assert(after.lastSaved == nil && after.lastError != nil, "inapp-finish-missing-error")
                }
            }

        case .chooseFolder(let path):
            try assert(after.folderPath == path && after.hasCustomFolder, "choose-folder-applies")

        case .resetFolder:
            try assert(after.folderPath == "/Users/test/Downloads" && !after.hasCustomFolder, "reset-folder-default")

        case .setBackend(let id):
            if id == BackendRules.surgeID || id == BackendRules.builtinID {
                try assert(after.backendID == id, "set-backend")
                try assert(after.plan == before.plan || before.surgeInstalled, "builtin-fallback-without-surge")
            } else {
                try assert(after.backendID == before.backendID, "invalid-backend-ignored")
            }

        case .setSurgeInstalled(let flag):
            try assert(after.surgeInstalled == flag, "set-surge-installed")
            if !flag {
                try assert(after.plan == BackendRules.builtinID, "no-surge-means-builtin")
            }

        case .copyURL:
            if let hash = after.targetHash, let index = after.targetIndex {
                try assert(after.copiedURL == "http://127.0.0.1:11470/\(hash)/\(index)?external=1&download=1", "copy-url")
            }
        }
    }

    func check(_ w: World<SavingProbe>) throws {
        let app = w.app("saving", SavingApp.self).current()
        try assert(!(app.lastSaved != nil && app.lastError != nil), "never-both-saved-and-error")
        try assert(Set(app.surgeJobIDs).count == app.surgeJobIDs.count, "surge-jobs-unique")
        try assert(app.surgeJobIDs.count == app.surgeJobFolders.count && app.surgeJobIDs.count == app.surgeJobPhases.count, "surge-job-arrays-aligned")
        try assert(app.inAppIDs.count == app.inAppFractions.count && app.inAppIDs.count == app.inAppFolders.count, "inapp-arrays-aligned")
        try assert(app.inAppFractions.allSatisfy { $0 >= 0 && $0 <= 1 }, "inapp-fractions-in-range")
        if !app.surgeInstalled {
            try assert(app.plan == BackendRules.builtinID, "no-surge-means-builtin")
        }
        if app.surgeNotice != nil {
            try assert(!app.pendingFolders.isEmpty, "notice-implies-pending")
        }
        if let copied = app.copiedURL, let hash = app.targetHash, let index = app.targetIndex {
            try assert(copied == "http://127.0.0.1:11470/\(hash)/\(index)?external=1&download=1", "copy-url")
        }
    }
}
