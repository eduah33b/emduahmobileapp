import AppKit
import ImageIO

enum ScreenSaverInstaller {
    private static var installedBundle: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Screen Savers/EMDuah.saver")
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: installedBundle.path) }

    static func install() throws {
        guard let bundle = Bundle.main.url(forResource: "EMDuah", withExtension: "saver") else {
            throw AppFailure("The EMDuah screen saver bundle is missing.")
        }
        let manager = FileManager.default
        let target = installedBundle
        let folder = target.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".EMDuah-\(UUID().uuidString).saver")
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: bundle, to: temporary)
        if manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: target)
        }
    }

    static func publish(_ source: URL, name: String, isVideo: Bool, validate: Bool) async throws {
        let manager = FileManager.default
        let directory = ScreenSaverMedia.directory
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        } catch CocoaError.fileWriteFileExists {}
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard values.isDirectory == true, values.isSymbolicLink == false,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            throw AppFailure("The EMDuah screen saver media folder is unavailable or has unexpected permissions.")
        }

        let suffix = isVideo ? source.pathExtension : "jpg"
        let media = ScreenSaverMedia(filename: "media-\(UUID().uuidString).\(suffix)", isVideo: isVideo, name: name)
        var published = false
        defer { if !published { try? manager.removeItem(at: media.url) } }
        if isVideo {
            try manager.copyItem(at: source, to: media.url)
            if validate {
                let poster = directory.appendingPathComponent("preview-\(UUID().uuidString).jpg")
                defer { try? manager.removeItem(at: poster) }
                _ = try await VideoWallpaper.prepare(media.url, poster: poster)
            }
        } else if validate {
            try WallpaperEngine.prepare(source: source, destination: media.url)
        } else {
            try manager.copyItem(at: source, to: media.url)
        }
        let previous = ScreenSaverMedia.load()
        try JSONEncoder().encode(media).write(to: ScreenSaverMedia.manifest, options: .atomic)
        published = true
        if let previous { try? manager.removeItem(at: previous.url) }
    }
}
