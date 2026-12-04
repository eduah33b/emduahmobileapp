import Darwin
import Foundation

struct ScreenSaverMedia: Codable {
    let filename: String
    let isVideo: Bool
    let name: String

    static var directory: URL {
        URL(fileURLWithPath: "/Users/Shared/EMDuah-ScreenSaver-\(getuid())", isDirectory: true)
    }

    static var manifest: URL { directory.appendingPathComponent("current.json") }
    var url: URL { Self.directory.appendingPathComponent(filename) }

    static func load() -> Self? {
        guard let data = try? Data(contentsOf: manifest),
              let media = try? JSONDecoder().decode(Self.self, from: data),
              media.filename.hasPrefix("media-"),
              media.filename == (media.filename as NSString).lastPathComponent else { return nil }
        return media
    }
}
