import AppKit
import AVFoundation
import ScreenSaver

@objc(EMDuahSaverView)
final class EMDuahSaverView: ScreenSaverView {
    private var filename: String?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var mediaLayer: CALayer?

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        animationTimeInterval = 1
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override func startAnimation() {
        super.startAnimation()
        refresh()
    }

    override func animateOneFrame() { refresh() }

    override func layout() {
        super.layout()
        mediaLayer?.frame = bounds
    }

    override func stopAnimation() {
        clearMedia()
        super.stopAnimation()
    }

    private func refresh() {
        let media = ScreenSaverMedia.load()
        guard media?.filename != filename else { return }
        clearMedia()
        guard let media else { return }

        let displayLayer: CALayer
        if media.isVideo {
            let queue = AVQueuePlayer()
            queue.isMuted = true
            let item = AVPlayerItem(url: media.url)
            looper = AVPlayerLooper(player: queue, templateItem: item)
            player = queue
            let video = AVPlayerLayer(player: queue)
            video.videoGravity = .resizeAspectFill
            displayLayer = video
        } else {
            guard let image = NSImage(contentsOf: media.url) else { return }
            let picture = CALayer()
            picture.contents = image
            picture.contentsGravity = .resizeAspectFill
            displayLayer = picture
        }
        displayLayer.frame = bounds
        layer?.addSublayer(displayLayer)
        mediaLayer = displayLayer
        filename = media.filename
        player?.play()
    }

    private func clearMedia() {
        player?.pause()
        looper = nil
        player = nil
        mediaLayer?.removeFromSuperlayer()
        mediaLayer = nil
        filename = nil
    }
}
