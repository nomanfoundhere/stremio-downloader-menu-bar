import Foundation
import StremioCore
import TearHost

struct SelectionProbe: Sendable {
    var before: SelectionReply?
    var action: SelectionAction?
}

struct SelectionTest: TearTest {
    typealias State = SelectionProbe
    typealias Action = SelectionAction

    static let fixtures = ["pack", "packPlaying", "packShrunk", "movie", "two", "twoMoviePlaying", "empty", "offline"]

    func info() -> TestInfo {
        TestInfo(
            id: "selection",
            description: "stream list parsing, highlighted row vs download target, arrow-key movement and the copied URL",
            maxSteps: 12,
            hosts: ["sel"]
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["sel": AnyTearHost(SelectionApp.self)]
    }

    func state() -> SelectionProbe { SelectionProbe() }

    func choices(_ w: World<SelectionProbe>) -> [Choice<SelectionAction>] {
        let app = w.app("sel", SelectionApp.self).current()
        var out: [Choice<SelectionAction>] = Self.fixtures.map { .exact(.refresh($0)) }
        if app.online {
            out.append(.exact(.arrowUp, weight: 2))
            out.append(.exact(.arrowDown, weight: 2))
            out.append(.exact(.copyURL, weight: 2))
            for row in app.files {
                out.append(.exact(.select(hash: row.hash, fileIndex: row.index)))
            }
            // A stale selection that no longer exists must be ignored like a click on nothing.
            out.append(.exact(.select(hash: "missing", fileIndex: 99)))
        }
        return out
    }

    func act(_ w: inout World<SelectionProbe>, _ action: SelectionAction) throws {
        let app = w.app("sel", SelectionApp.self)
        w.state.before = app.current()
        w.state.action = action
        _ = w.send("sel", action)
    }

    func reply(_ w: inout World<SelectionProbe>, _ sent: Sent, _ reply: JSONValue) throws {
        guard let before = w.state.before, let action = w.state.action else { return }
        let after = try decodeJSON(reply, as: SelectionReply.self)

        // Invariants that hold after every action.
        if after.targetHash != nil {
            try assert(after.targetIndex != nil, "target-has-index")
            let highlighted = after.highlighted.map { "\($0.hash)#\($0.index)" }
            try assert(highlighted == ["\(after.targetHash!)#\(after.targetIndex!)"], "highlight-matches-target",
                       "target is \(after.targetHash!)#\(after.targetIndex!) but highlighted rows are \(highlighted)")
        } else {
            try assert(after.highlighted.isEmpty, "no-target-no-highlight",
                       "no target but highlighted rows are \(after.highlighted)")
        }
        if !after.online {
            try assert(after.files.isEmpty && after.targetHash == nil, "offline-has-no-target")
        } else if !after.files.isEmpty {
            try assert(after.targetHash != nil, "online-has-target")
        }

        switch action {
        case .refresh(let key):
            if key == "offline" {
                try assert(!after.online, "offline-refresh-clears-online")
                try assert(after.targetHash == nil, "offline-refresh-clears-target")
            } else {
                try assert(after.online, "refresh-is-online")
            }

        case .select(let hash, let index):
            let existed = before.files.contains(where: { $0.hash == hash && $0.index == index })
            let expected = existed ? SelectionReply.Row(hash: hash, index: index) : nil
            if let expected {
                try assert(after.targetHash == expected.hash && after.targetIndex == expected.index, "select-existing-row",
                           "clicked \(hash)#\(index) but target is \(String(describing: after.targetHash))#\(String(describing: after.targetIndex))")
            } else {
                try assert(after.targetHash == before.targetHash && after.targetIndex == before.targetIndex, "select-missing-row-ignored")
            }
            try assert(!after.moved, "select-is-not-a-move")

        case .arrowDown, .arrowUp:
            let delta = action == .arrowDown ? 1 : -1
            let flat = before.files
            guard let current = flat.firstIndex(where: { $0.hash == before.targetHash && $0.index == before.targetIndex }) else {
                try assert(!after.moved, "move-without-target-stays")
                return
            }
            let next = min(max(current + delta, 0), flat.count - 1)
            let expected = flat[next]
            try assert(after.targetHash == expected.hash && after.targetIndex == expected.index, "arrow-moves-one-row",
                       "expected \(expected.hash)#\(expected.index), got \(String(describing: after.targetHash))#\(String(describing: after.targetIndex))")
            try assert(after.moved == (next != current), "arrow-moved-flag",
                       "moved is \(after.moved) for \(current) -> \(next)")

        case .copyURL:
            if let hash = after.targetHash, let index = after.targetIndex {
                let expected = "http://127.0.0.1:11470/\(hash)/\(index)?external=1&download=1"
                try assert(after.copiedURL == expected, "copy-uses-target-url", "copied \(after.copiedURL ?? "nil"), expected \(expected)")
            } else {
                try assert(after.copiedURL == before.copiedURL, "copy-without-target-keeps-url")
            }
        }
    }

    func check(_ w: World<SelectionProbe>) throws {
        let app = w.app("sel", SelectionApp.self).current()
        if let hash = app.targetHash, let index = app.targetIndex {
            let expected = SelectionReply.Row(hash: hash, index: index)
            try assert(app.highlighted == [expected], "highlight-matches-target")
        } else {
            try assert(app.highlighted.isEmpty, "no-target-no-highlight")
        }
        if app.online && !app.files.isEmpty {
            try assert(app.targetHash != nil, "online-has-target")
        }
    }
}
