import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class VideoWallpaper {
    private final class DesktopWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class PhotoView: NSView {
        let image: CGImage
        var layout: WallpaperLayout = .cover
        var scale: CGFloat = 1

        init(image: CGImage) {
            self.image = image
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(bounds)
            let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
            if layout == .tile {
                context.draw(image, in: CGRect(origin: .zero, size: size), byTiling: true)
                return
            }
            let widthScale = bounds.width / size.width
            let heightScale = bounds.height / size.height
            let factor: CGFloat
            switch layout {
            case .center: factor = 1
            case .cover: factor = max(widthScale, heightScale)
            default: factor = min(widthScale, heightScale)
            }
            let width = size.width * factor
            let height = size.height * factor
            context.draw(image, in: CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                            width: width, height: height))
        }
    }

    private struct Surface {
        let window: NSWindow
        let player: AVQueuePlayer
        let looper: AVPlayerLooper
        let layer: AVPlayerLayer
    }

    private var surfaces: [NSNumber: Surface] = [:]
    private var asset: AVURLAsset?
    private var photo: CGImage?
    private var photoWindows: [NSNumber: NSWindow] = [:]
    private var posterSize = CGSize.zero
    private var layout = WallpaperLayout.cover
    private var muted = true
    var suspended = false {
        didSet { if suspended != oldValue { updatePlayback() } }
    }

    nonisolated static func prepare(_ source: URL, poster: URL) async throws -> CGSize {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        guard try await asset.load(.isPlayable), duration.seconds.isFinite, duration.seconds > 0,
              try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw AppFailure("Choose a playable video with a video track.")
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 8192, height: 8192)
        let (frame, _) = try await generator.image(at: .zero)
        guard let writer = CGImageDestinationCreateWithURL(poster as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AppFailure("Could not save the video’s wallpaper preview.")
        }
        CGImageDestinationAddImage(writer, frame, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else {
            throw AppFailure("Could not save the video’s wallpaper preview.")
        }
        return CGSize(width: frame.width, height: frame.height)
    }

    nonisolated static func encodeGIF(_ source: URL, to destination: URL) async throws {
        guard let gif = CGImageSourceCreateWithURL(source as CFURL, nil),
              CGImageSourceGetType(gif) == UTType.gif.identifier as CFString,
              CGImageSourceGetStatus(gif) == .statusComplete,
              let first = gifFrame(gif, at: 0) else {
            throw AppFailure("Could not read the GIF.")
        }
        // H.264 requires even dimensions. Bound the resolution of the cached movie.
        let width = first.width + first.width % 2
        let height = first.height + first.height % 2
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let buffers = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        guard writer.canAdd(track) else { throw AppFailure("Could not encode the GIF.") }
        writer.add(track)
        guard writer.startWriting() else { throw writer.error ?? AppFailure("Could not start encoding the GIF.") }
        writer.startSession(atSourceTime: .zero)

        var time = CMTime.zero
        do {
            let count = CGImageSourceGetCount(gif)
            for index in 0..<count {
                try Task.checkCancellation()
                let deadline = ContinuousClock.now + .seconds(20)
                while !track.isReadyForMoreMediaData {
                    guard writer.status == .writing, ContinuousClock.now < deadline else {
                        throw writer.error ?? AppFailure("Encoding the GIF timed out.")
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard let frame = index == 0 ? first : gifFrame(gif, at: index),
                      let pool = buffers.pixelBufferPool else { throw AppFailure("Could not read a GIF frame.") }
                try appendGIFFrame(frame, to: buffers, using: pool, at: time)
                let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
                let timing = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = (timing?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (timing?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
                let seconds = count == 1 ? 1 : (delay.isFinite && delay >= 0.02 ? delay : 0.1)
                time = time + CMTime(seconds: seconds, preferredTimescale: 600)
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        writer.endSession(atSourceTime: time)
        track.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? AppFailure("Could not save the GIF movie.") }
    }

    private nonisolated static func gifFrame(_ source: CGImageSource, at index: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1920
        ] as CFDictionary)
    }

    private nonisolated static func appendGIFFrame(_ frame: CGImage, to target: AVAssetWriterInputPixelBufferAdaptor,
                                                   using pool: CVPixelBufferPool, at time: CMTime) throws {
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess, let pixelBuffer else {
            throw AppFailure("Could not allocate a GIF frame.")
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        do {
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixelBuffer), width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else {
                throw AppFailure("Could not render a GIF frame.")
            }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(bounds)
            context.draw(frame, in: bounds)
        }
        guard target.append(pixelBuffer, withPresentationTime: time) else {
            throw AppFailure("Could not write a GIF frame.")
        }
    }


    func show(_ url: URL, posterSize: CGSize, layout: WallpaperLayout, muted: Bool) {
        stop()
        asset = AVURLAsset(url: url)
        self.posterSize = posterSize
        self.layout = layout
        self.muted = muted
        updateScreens()
    }

    func showPhoto(_ image: CGImage, layout: WallpaperLayout) {
        stop()
        photo = image
        self.layout = layout
        updateScreens()
    }

    func configure(layout: WallpaperLayout, muted: Bool) {
        self.layout = layout
        self.muted = muted
        updateScreens()
    }

    func updateScreens() {
        let screens = NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0, screen) }
        }
        let connected = Set(screens.map(\.0))
        for id in Array(photoWindows.keys) where !connected.contains(id) {
            photoWindows.removeValue(forKey: id)?.orderOut(nil)
        }
        if let photo {
            for (id, screen) in screens {
                let window = photoWindows[id] ?? makeWindow(screen: screen)
                if window.contentView as? PhotoView == nil { window.contentView = PhotoView(image: photo) }
                if let view = window.contentView as? PhotoView {
                    view.scale = screen.backingScaleFactor
                    view.layout = layout == .dynamic ? WallpaperEngine.dynamicLayout(
                        image: CGSize(width: photo.width, height: photo.height),
                        display: screen.convertRectToBacking(screen.frame).size) : layout
                    view.needsDisplay = true
                }
                window.setFrame(screen.frame, display: true)
                photoWindows[id] = window
            }
        }
        guard let asset else { updatePlayback(); return }
        for id in Array(surfaces.keys) where !connected.contains(id) {
            surfaces.removeValue(forKey: id)?.window.orderOut(nil)
        }
        for (id, screen) in screens {
            let surface = surfaces[id] ?? makeSurface(asset: asset, screen: screen)
            surfaces[id] = surface
            surface.window.setFrame(screen.frame, display: true)
            surface.player.isMuted = muted || id != screens.first?.0
            let resolvedLayout = layout == .dynamic
                ? WallpaperEngine.dynamicLayout(image: posterSize, display: screen.convertRectToBacking(screen.frame).size)
                : layout
            let bounds = surface.window.contentView!.bounds
            if resolvedLayout == .center {
                let width = posterSize.width / screen.backingScaleFactor
                let height = posterSize.height / screen.backingScaleFactor
                surface.layer.frame = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2,
                                             width: width, height: height)
            } else {
                surface.layer.frame = bounds
            }
            surface.layer.videoGravity = resolvedLayout == .cover ? .resizeAspectFill : .resizeAspect
        }
        updatePlayback()
    }

    func stop() {
        for surface in surfaces.values {
            surface.player.pause()
            surface.window.orderOut(nil)
        }
        surfaces.removeAll()
        for window in photoWindows.values { window.orderOut(nil) }
        photoWindows.removeAll()
        photo = nil
        asset = nil
    }

    private func makeWindow(screen: NSScreen) -> NSWindow {
        let window = DesktopWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.canHide = false
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.backgroundColor = .black
        return window
    }

    private func makeSurface(asset: AVURLAsset, screen: NSScreen) -> Surface {
        let window = makeWindow(screen: screen)
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        let player = AVQueuePlayer()
        player.isMuted = true
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
        let layer = AVPlayerLayer(player: player)
        view.layer?.addSublayer(layer)
        window.contentView = view
        return Surface(window: window, player: player, looper: looper, layer: layer)
    }

    private func updatePlayback() {
        for window in photoWindows.values {
            if suspended { window.orderOut(nil) }
            else if !window.isVisible { window.orderFrontRegardless() }
        }
        for surface in surfaces.values {
            if suspended {
                surface.player.pause()
                surface.window.orderOut(nil)
            } else {
                if !surface.window.isVisible { surface.window.orderFrontRegardless() }
                if surface.player.rate == 0 { surface.player.play() }
            }
        }
    }
}
