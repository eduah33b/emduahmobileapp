import AppKit
import ImageIO
import UniformTypeIdentifiers

struct WallpaperEngine {
    static func thumbnail(_ url: URL, maxSize: Int = 1600) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize
        ] as CFDictionary)
    }

    static func prepare(source: URL, destination: URL) throws {
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: destination) } }
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 8192,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AppFailure("macOS could not decode this image. Try another wallpaper.")
        }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw AppFailure("The wallpaper image could not be saved.") }
        completed = true
    }

    static func tiledImage(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw AppFailure("Could not prepare a tiled wallpaper for this display.")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height), byTiling: true)
        guard let tiled = context.makeImage() else { throw AppFailure("Could not create the tiled wallpaper.") }
        return tiled
    }

    private static func makeTiles(_ source: URL, sizes: [CGSize]) throws -> [URL] {
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw AppFailure("Could not read the wallpaper image.")
        }
        var files: [String: URL] = [:]
        var created: [URL] = []
        do {
            return try sizes.map { size in
                let factor = min(1, 8192 / max(size.width, size.height))
                let width = max(1, Int(size.width * factor))
                let height = max(1, Int(size.height * factor))
                let dimensions = "\(width)x\(height)"
                if let existing = files[dimensions] { return existing }
                let tiled = try tiledImage(image, width: width, height: height)
                let file = source.deletingLastPathComponent().appendingPathComponent("tile-\(UUID().uuidString).jpg")
                created.append(file)
                guard let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                    throw AppFailure("Could not save the tiled wallpaper.")
                }
                CGImageDestinationAddImage(writer, tiled, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
                guard CGImageDestinationFinalize(writer) else { throw AppFailure("Could not save the tiled wallpaper.") }
                files[dimensions] = file
                return file
            }
        } catch {
            for file in created { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    static func dynamicLayout(image: CGSize, display: CGSize) -> WallpaperLayout {
        guard image.width > 0, image.height > 0, display.width > 0, display.height > 0 else {
            return .contain
        }
        let widthFraction = image.width / display.width
        let heightFraction = image.height / display.height
        let smallerFraction = min(widthFraction, heightFraction)
        let largerFraction = max(widthFraction, heightFraction)

        // Tile only when at least three full copies fit on both axes and the image is not a narrow strip.
        if largerFraction <= 1.0 / 3, (0.5...2).contains(image.width / image.height) { return .tile }
        if smallerFraction >= 0.8, largerFraction <= 1, smallerFraction < 1 { return .center }
        // Filling retains this fraction of the original image area.
        if smallerFraction / largerFraction >= 0.85 { return .cover }
        return .contain
    }

    static func desktopOptions(_ layout: WallpaperLayout) -> [NSWorkspace.DesktopImageOptionKey: Any] {
        let scaling: NSImageScaling
        switch layout {
        case .dynamic, .cover, .contain, .tile: scaling = .scaleProportionallyUpOrDown
        case .center: scaling = .scaleNone
        }
        return [.imageScaling: scaling.rawValue, .allowClipping: layout == .cover || layout == .tile,
                .fillColor: NSColor.black]
    }

    @MainActor
    static func apply(_ file: URL, layout: WallpaperLayout, commit: () throws -> Void) async throws {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { throw AppFailure("Connect a display before applying wallpaper.") }
        let sizes = screens.map { $0.convertRectToBacking($0.frame).size }
        let layouts: [WallpaperLayout]
        if layout == .dynamic {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else {
                throw AppFailure("Could not read the wallpaper image dimensions.")
            }
            let image = CGSize(width: width, height: height)
            layouts = sizes.map { dynamicLayout(image: image, display: $0) }
        } else {
            layouts = Array(repeating: layout, count: screens.count)
        }
        var files = Array(repeating: file, count: screens.count)
        let tileIndices = layouts.indices.filter { layouts[$0] == .tile }
        if !tileIndices.isEmpty {
            let tileSizes = tileIndices.map { sizes[$0] }
            let tiles = try await Task.detached(priority: .userInitiated) { try makeTiles(file, sizes: tileSizes) }.value
            for (index, tile) in zip(tileIndices, tiles) {
                files[index] = tile
            }
        }
        let workspace = NSWorkspace.shared
        let originals = screens.map { (screen: $0, url: workspace.desktopImageURL(for: $0),
                                        options: workspace.desktopImageOptions(for: $0) ?? [:]) }
        var changed = 0
        do {
            for index in screens.indices {
                try workspace.setDesktopImageURL(files[index], for: screens[index], options: desktopOptions(layouts[index]))
                changed += 1
            }
            try commit()
        } catch {
            // Keep the candidate on disk if a display cannot be restored after a partial failure.
            for previous in originals.prefix(changed) {
                if let url = previous.url {
                    try? workspace.setDesktopImageURL(url, for: previous.screen, options: previous.options)
                }
            }
            throw error
        }
    }
}
