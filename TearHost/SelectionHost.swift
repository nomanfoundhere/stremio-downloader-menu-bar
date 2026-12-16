import Foundation
import StremioCore
import TearHost

enum SelectionAction: Codable, Sendable, Equatable {
    case refresh(String)
    case select(hash: String, fileIndex: Int)
    case arrowUp
    case arrowDown
    case copyURL
}

struct SelectionReply: Codable, Sendable, Equatable {
    struct Row: Codable, Sendable, Equatable {
        let hash: String
        let index: Int
    }

    let online: Bool
    let files: [Row]
    let targetHash: String?
    let targetIndex: Int?
    let highlighted: [Row]
    let copiedURL: String?
    let moved: Bool
}

/// The real selection rules from StremioCore: the torrents parsed from a /stats.json
/// payload, the highlighted row, the download target, arrow-key movement and the copied URL.
final class SelectionApp: TearHostApp, @unchecked Sendable {
    typealias Action = SelectionAction
    typealias Reply = SelectionReply
    typealias Snap = JSONValue

    private let lock = NSLock()
    private var online = false
    private var torrents: [ActiveTorrent] = []
    private var selectedHash: String?
    private var selectedIndex: Int?
    private var copiedURL: String?
    private var moved = false

    init(ctx: HostCtx) {
        _ = ctx
    }

    private func reply() -> SelectionReply {
        let files = torrents.flatMap { torrent in
            torrent.files.map { SelectionReply.Row(hash: torrent.infoHash, index: $0.index) }
        }
        let highlighted = torrents.flatMap { torrent in
            torrent.files.filter { SelectionRules.isSelected(torrent, $0, in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex) }
                .map { SelectionReply.Row(hash: torrent.infoHash, index: $0.index) }
        }
        let target = SelectionRules.target(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex)
        return SelectionReply(online: online,
                              files: files,
                              targetHash: target?.torrent.infoHash,
                              targetIndex: target?.file.index,
                              highlighted: highlighted,
                              copiedURL: copiedURL,
                              moved: moved)
    }

    func current() -> SelectionReply {
        lock.lock()
        defer { lock.unlock() }
        return reply()
    }

    func act(_ action: SelectionAction, ctx: HostCtx) throws -> SelectionReply {
        lock.lock()
        defer { lock.unlock() }
        moved = false
        switch action {
        case .refresh(let key):
            if key == "offline" {
                online = false
                torrents = []
            } else if let text = Fixtures.statsJSON(key), let parsed = StatsParser.parse(text: text) {
                online = true
                torrents = parsed
            } else {
                online = true
                torrents = []
            }
        case .select(let hash, let index):
            if let torrent = torrents.first(where: { $0.infoHash == hash }),
               torrent.files.contains(where: { $0.index == index }) {
                selectedHash = hash
                selectedIndex = index
            }
        case .arrowUp:
            if let next = SelectionRules.moved(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex, by: -1) {
                selectedHash = next.hash
                selectedIndex = next.index
                moved = true
            }
        case .arrowDown:
            if let next = SelectionRules.moved(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex, by: 1) {
                selectedHash = next.hash
                selectedIndex = next.index
                moved = true
            }
        case .copyURL:
            if let target = SelectionRules.target(in: torrents, selectedHash: selectedHash, selectedIndex: selectedIndex) {
                copiedURL = SelectionRules.downloadURL(infoHash: target.torrent.infoHash, fileIndex: target.file.index)
            }
        }
        return reply()
    }

    func observe(ctx: HostCtx) -> JSONValue? {
        let snap = current()
        return .object([
            "online": .bool(snap.online),
            "files": .number(Double(snap.files.count)),
            "targetHash": snap.targetHash.map { .string($0) } ?? .null,
            "targetIndex": snap.targetIndex.map { .number(Double($0)) } ?? .null,
            "copiedURL": snap.copiedURL.map { .string($0) } ?? .null,
        ])
    }
}
