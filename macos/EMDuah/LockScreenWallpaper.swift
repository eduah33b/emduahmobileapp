import AppKit
import AVFoundation
import Darwin
import ImageIO

enum LockScreenWallpaper {
    static var supported: Bool {
        (14...15).contains(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    private static let cache = URL(fileURLWithPath:
        "/Library/Application Support/com.apple.idleassetsd/Customer/4KSDR240FPS", isDirectory: true)

    static func selectedSlot() throws -> UUID {
        guard supported else { throw AppFailure("Aerial replacement is available on macOS Sonoma and Sequoia.") }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        let data = try Data(contentsOf: url)
        guard let store = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw AppFailure("Could not read the macOS wallpaper selection.")
        }
        guard let id = try selectedSlot(in: store), FileManager.default.fileExists(atPath: target(id).path) else {
            throw AppFailure("Select one downloaded Apple Aerial in System Settings → Wallpaper, then try again.")
        }
        return id
    }

    static func selectedSlot(in store: [String: Any]) throws -> UUID? {
        func slots(_ node: Any?) -> Set<UUID> {
            guard let node = node as? [String: Any] else { return [] }
            var result = Set<UUID>()
            for key in ["Linked", "Desktop", "Idle"] {
                guard let part = node[key] as? [String: Any], let content = part["Content"] as? [String: Any],
                      let choices = content["Choices"] as? [[String: Any]] else { continue }
                for choice in choices where (choice["Provider"] as? String)?.hasSuffix(".aerials") == true {
                    guard let data = choice["Configuration"] as? Data,
                          let decoded = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          let value = decoded["assetID"] as? String, let id = UUID(uuidString: value) else { continue }
                    result.insert(id)
                }
            }
            return result
        }

        var choices = slots(store["AllSpacesAndDisplays"])
        if choices.isEmpty {
            choices = slots(store["SystemDefault"])
            for display in (store["Displays"] as? [String: Any] ?? [:]).values { choices.formUnion(slots(display)) }
            for space in (store["Spaces"] as? [String: Any] ?? [:]).values {
                guard let entry = space as? [String: Any] else { continue }
                choices.formUnion(slots(entry["Default"]))
                for display in (entry["Displays"] as? [String: Any] ?? [:]).values { choices.formUnion(slots(display)) }
            }
        }
        guard choices.count <= 1 else {
            throw AppFailure("Select the same single Apple Aerial across your Spaces and displays, then try again.")
        }
        return choices.first
    }

    private static func target(_ slot: UUID) -> URL { cache.appendingPathComponent(slot.uuidString + ".mov") }

    static func canUpdate(_ slot: UUID) -> Bool {
        let manager = FileManager.default
        let url = target(slot)
        guard (try? manager.attributesOfItem(atPath: url.path)[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              manager.fileExists(atPath: url.appendingPathExtension("emduah-original").path) else { return false }
        return manager.isWritableFile(atPath: url.path)
    }

    static func install(_ movie: URL, in slot: UUID, allowAuthorization: Bool = true) throws {
        if canUpdate(slot) {
            try updateMediaFile(target(slot), from: movie)
            restartWallpaperAgent()
        } else if allowAuthorization {
            try replace(slot, with: movie)
        } else {
            throw AppFailure("Use a Lock Screen update button to authorize this Apple Aerial before it can rotate automatically.")
        }
    }

    static func restore(_ slot: UUID) throws {
        try replace(slot, with: nil)
    }

    // Only the selected Aerial movie is owned by the current user. Its directory and
    // original backup retain their system ownership, so replacing the file still requires authorization.
    private static func updateMediaFile(_ target: URL, from movie: URL) throws {
        let handle = open(target.path, O_WRONLY | O_NOFOLLOW)
        guard handle >= 0 else { throw AppFailure("Could not open the selected Aerial for rotation.") }
        let destination = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
        defer { try? destination.close() }
        var info = stat()
        guard fstat(handle, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw AppFailure("The selected Aerial permissions changed. Authorize it again.")
        }

        let rollback = movie.deletingLastPathComponent().appendingPathComponent("aerial-rollback-\(UUID().uuidString).mov")
        try FileManager.default.copyItem(at: target, to: rollback)
        defer { try? FileManager.default.removeItem(at: rollback) }
        func write(_ source: URL) throws {
            let reader = try FileHandle(forReadingFrom: source)
            defer { try? reader.close() }
            try destination.seek(toOffset: 0)
            while let chunk = try reader.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try destination.write(contentsOf: chunk)
            }
            try destination.truncate(atOffset: destination.offset())
            try destination.synchronize()
        }
        do { try write(movie) }
        catch {
            try? write(rollback)
            throw error
        }
    }

    private static func replace(_ slot: UUID, with movie: URL?) throws {
        guard supported else { throw AppFailure("The Aerial cache on this macOS version is unsupported.") }
        let destination = target(slot)
        let backup = destination.appendingPathExtension("emduah-original")
        let manager = FileManager.default
        guard manager.fileExists(atPath: destination.path), movie != nil || manager.fileExists(atPath: backup.path) else {
            throw AppFailure("The downloaded Aerial or its original backup is missing.")
        }

        let script = #"""
        on run argv
            set destination to quoted form of item 1 of argv
            set backup to quoted form of item 2 of argv
            set source to quoted form of item 3 of argv
            set owner to quoted form of item 4 of argv
            set command to "set -eu; dst=" & destination & "; backup=" & backup & "; src=" & source & "; owner=" & owner & "; "
            set command to command & "test -f \"$dst\" && test ! -L \"$dst\" && test ! -L \"$backup\" || exit 1; "
            if item 3 of argv is "" then
                set command to command & "test -f \"$backup\"; /bin/mv -f \"$backup\" \"$dst\""
            else
                set command to command & "test -f \"$src\"; tmp=$(/usr/bin/mktemp \"$dst.emduah.XXXXXXXX\"); trap '/bin/rm -f \"$tmp\"' EXIT; "
                set command to command & "if [ ! -f \"$backup\" ]; then /bin/cp -p \"$dst\" \"$tmp\"; /bin/ln \"$tmp\" \"$backup\"; "
                set command to command & "/bin/rm \"$tmp\"; tmp=$(/usr/bin/mktemp \"$dst.emduah.XXXXXXXX\"); fi; "
                set command to command & "/bin/cp -p \"$dst\" \"$tmp\"; /bin/cat \"$src\" > \"$tmp\"; /usr/sbin/chown \"$owner\" \"$tmp\"; /bin/mv -f \"$tmp\" \"$dst\""
            end if
            do shell script command with administrator privileges
        end run
        """#
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script, destination.path, backup.path, movie?.path ?? "", String(getuid())]
        let errors = Pipe()
        task.standardError = errors
        try task.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            let message = String(decoding: diagnostics, as: UTF8.self)
            if message.contains("(-128)") { throw AppFailure("Lock-screen change canceled.") }
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppFailure(detail.isEmpty ? "Could not replace the selected Apple Aerial." : detail)
        }

        restartWallpaperAgent()
    }

    private static func restartWallpaperAgent() {
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        agent.arguments = ["-u", NSUserName(), "WallpaperAgent"]
        agent.standardError = FileHandle.nullDevice
        try? agent.run()
    }

    static func prepare(_ source: URL, isVideo: Bool, output: URL) async throws {
        if isVideo {
            let asset = AVURLAsset(url: source)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw AppFailure("Choose a video with a picture track.")
            }
            let composition = AVMutableComposition()
            guard let destination = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw AppFailure("Could not prepare the lock-screen movie.")
            }
            destination.preferredTransform = try await track.load(.preferredTransform)
            let range = try await track.load(.timeRange)
            try destination.insertTimeRange(range, of: track, at: .zero)
            guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality),
                  export.supportedFileTypes.contains(.mov) else {
                throw AppFailure("Could not convert the video to a QuickTime movie.")
            }
            export.outputURL = output
            export.outputFileType = .mov
            export.shouldOptimizeForNetworkUse = true
            await export.export()
            guard export.status == .completed else {
                throw export.error ?? AppFailure("Could not convert the lock-screen video.")
            }
        } else {
            try await stillMovie(source, to: output)
        }
    }

    private static func stillMovie(_ source: URL, to output: URL) async throws {
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1920
              ] as CFDictionary) else {
            throw AppFailure("Could not read the lock-screen image.")
        }
        let width = 1920
        let height = 1080
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32ARGB,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw AppFailure("Could not prepare the image frame.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else {
                throw AppFailure("Could not render the image frame.")
            }
            let canvas = CGRect(x: 0, y: 0, width: width, height: height)
            let scale = max(canvas.width / CGFloat(image.width), canvas.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(canvas)
            context.draw(image, in: CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
                                            width: size.width, height: size.height))
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let inputTrack = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inputTrack, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(inputTrack) else { throw AppFailure("Could not encode the lock-screen image.") }
        writer.add(inputTrack)
        guard writer.startWriting() else { throw writer.error ?? AppFailure("Could not start encoding the image.") }
        writer.startSession(atSourceTime: .zero)
        let deadline = ContinuousClock.now + .seconds(20)
        do {
            for frame in 0..<30 {
                while !inputTrack.isReadyForMoreMediaData {
                    guard writer.status == .writing, ContinuousClock.now < deadline else {
                        throw writer.error ?? AppFailure("Encoding the lock-screen image timed out.")
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                    throw writer.error ?? AppFailure("Could not write the lock-screen image.")
                }
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        inputTrack.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? AppFailure("Could not save the lock-screen image.")
        }
    }
}
