import Foundation

enum Fixtures {
    static let packHash = "1111111111111111111111111111111111111111"
    static let movieHash = "2222222222222222222222222222222222222222"
    static let packName = "Aqua.Teen.Hunger.Force.S01.1080p.HMAX.WEBRip.DD.2.0.x265-EDGE2020"
    static let movieName = "Some.Movie.2020.1080p.BluRay.x264-GROUP"
    static let episodes = ["Rabbot", "Escape.from.Leprechaupolis", "Bus.of.the.Undead", "Mayhem.of.the.Mooninites"]

    static func pack(selections: [Int] = []) -> [String: Any] {
        let files: [[String: Any]] = episodes.enumerated().map { index, title in
            [
                "name": "Aqua.Teen.Hunger.Force.S01E0\(index + 1).\(title).1080p.HMAX.WEBRip.DD.2.0.H.265.-EDGE2020.mkv",
                "length": (index + 1) * 1000
            ]
        }
        return ["name": packName, "files": files, "selections": selections]
    }

    static func shrunkPack() -> [String: Any] {
        var torrent = pack()
        torrent["files"] = Array((torrent["files"] as! [[String: Any]]).prefix(2))
        return torrent
    }

    static func movie() -> [String: Any] {
        [
            "name": movieName,
            "files": [["name": "\(movieName).mkv", "length": 2_000_000_000]],
            "selections": [Int]()
        ]
    }

    static func statsJSON(_ key: String) -> String? {
        let root: [String: Any]
        switch key {
        case "pack":
            root = [packHash: pack()]
        case "packPlaying":
            root = [packHash: pack(selections: [2])]
        case "packShrunk":
            root = [packHash: shrunkPack()]
        case "movie":
            root = [movieHash: movie()]
        case "two":
            root = [packHash: pack(), movieHash: movie()]
        case "twoMoviePlaying":
            root = [packHash: pack(), movieHash: { var m = movie(); m["selections"] = [0]; return m }()]
        case "empty":
            root = [String: Any]()
        default:
            return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
