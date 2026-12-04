import AppKit
import Combine
import Network
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var state = SavedState()
    @Published private(set) var credentials: Credentials?
    @Published private(set) var busy = false
    @Published private(set) var options: VaultOptions?
    @Published private(set) var devices: SessionList?
    @Published private(set) var online = false
    @Published var errorMessage: String?
    @Published var loginAtLaunch = SMAppService.mainApp.status == .enabled
    @Published var now = Date()
    @Published private(set) var activity = ""
    @Published private(set) var preview: NSImage?
    @Published private(set) var screenSaverName = ScreenSaverMedia.load()?.name
    @Published private(set) var surfaceNotice: String?
    private var storage: AppStorage?
    private var api: VaultAPI?
    private let monitor = NWPathMonitor()
    private var timer: AnyCancellable?
    private var wakeObserver: NSObjectProtocol?
    private var failures: [WallpaperSurface: Int] = [:]
    private var sleeping = false
    private var sleepObserver: NSObjectProtocol?
    private let video = VideoWallpaper()
    private var videoObservers: [NSObjectProtocol] = []
    private var screenSleeping = false
    private var sessionInactive = false
    private var screenLocked = false

    init(storage: AppStorage? = nil, api: VaultAPI? = nil, startServices: Bool = true) {
        // A hosted test app must not access the real session or start its scheduler.
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
            ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
        if isTestHost && storage == nil { return }
        do {
            self.storage = try storage ?? AppStorage()
            state = try self.storage!.load()
            self.api = try api ?? VaultAPI()
            credentials = self.api?.credentials
            if credentials == nil {
                state.pauseAll()
                try self.storage!.save(state)
            }
        } catch {
            errorMessage = "Could not load local settings or Keychain. Check access to ~/Library/Application Support/com.emduah.personal.mac and relaunch. \(error.localizedDescription)"
        }
        guard startServices else { return }
        loadPreview()
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor in
                self?.online = connected
                self?.tick()
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.emduah.personal.network"))
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.tick()
        }
        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.sleeping = false
                self?.updateVideoSuspension()
                self?.tick()
            }
        }
        sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.sleeping = true
                self?.updateVideoSuspension()
            }
        }
        observeVideoEnvironment()
        Task { await restoreDesktopPresentation() }
        if credentials != nil { refreshOptions() }
    }

    var signedIn: Bool { credentials != nil }

    var status: String { rotationStatus(.desktop) }

    func rotationStatus(_ surface: WallpaperSurface) -> String {
        if surface == .desktop, busy, !activity.isEmpty { return activity }
        if !signedIn { return "Sign in to start" }
        if state.usesDesktop(surface) { return "Uses desktop configuration" }
        let rotation = state.rotation(surface)
        if !rotation.enabled && rotation.nextAt == nil { return "Rotation paused" }
        if surface == .lockScreen && !lockCanRotate {
            return "Use Next Lock Screen to authorize the selected Apple Aerial."
        }
        if !online { return "Waiting for internet" }
        guard let next = rotation.nextAt else { return "Ready to rotate" }
        let seconds = max(0, Int(next.timeIntervalSince(now)))
        if seconds == 0 { return "Update due" }
        if !rotation.enabled { return "Wallpaper update pending" }
        return "Next in \(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }

    private var lockCanRotate: Bool {
        state.lockScreenSlot.map(LockScreenWallpaper.canUpdate) ?? false
    }

    private func tick() {
        now = Date()
        guard !sleeping, signedIn, online, !busy else { return }
        let due = WallpaperSurface.allCases.compactMap { surface -> (WallpaperSurface, Date)? in
            guard !state.usesDesktop(surface), surface != .lockScreen || lockCanRotate else { return nil }
            let rotation = state.rotation(surface)
            guard rotation.enabled || rotation.nextAt != nil else { return nil }
            let deadline = rotation.nextAt ?? .distantPast
            return deadline <= now ? (surface, deadline) : nil
        }.min { $0.1 < $1.1 }
        if let due { nextWallpaper(for: due.0, allowAuthorization: false) }
    }

    // Every authenticated action passes this gate, so token rotation cannot race sign-out or another request.
    private func perform(_ label: String, operation: @escaping () async throws -> Void) {
        guard !busy, api != nil, storage != nil else { return }
        busy = true
        activity = label
        errorMessage = nil
        surfaceNotice = nil
        Task {
            defer {
                credentials = api?.credentials
                if credentials == nil {
                    video.stop()
                    state.pauseAll()
                    do { try storage?.save(state) } catch { errorMessage = error.localizedDescription }
                }
                busy = false
                activity = ""
            }
            do { try await operation() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func signIn(base: String, email: String, password: String) {
        perform("Signing in…") {
            try await self.api!.login(base: base, email: email, password: password)
            self.credentials = self.api!.credentials
            await self.restoreDesktopPresentation()
            self.options = try await self.api!.request("wallpaper/options")
        }
    }

    func recoverPassword(base: String) {
        perform("Opening account recovery…") {
            let url = try await self.api!.recoveryLink(base: base)
            NSWorkspace.shared.open(url)
        }
    }

    func refreshOptions() {
        perform("Loading media filters…") { self.options = try await self.api!.request("wallpaper/options") }
    }

    func loadDevices() {
        perform("Loading signed-in devices…") { self.devices = try await self.api!.request("sessions") }
    }

    func revokeDevice(_ id: String) {
        perform("Revoking device…") {
            try await self.api!.revoke(id)
            self.devices = try await self.api!.request("sessions")
        }
    }

    func signOut() {
        perform("Signing out…") {
            try await self.api!.signOut()
            self.credentials = nil
            self.devices = nil
            self.options = nil
            var updated = self.state
            updated.pauseAll()
            try self.storage!.save(updated)
            self.state = updated
        }
    }

    func saveProfile(_ profile: Profile, for surface: WallpaperSurface = .desktop) async throws {
        guard !busy else { throw AppFailure("Wait for the current update to finish.") }
        guard !state.usesDesktop(surface) else { throw AppFailure("Switch to a separate configuration before editing.") }
        let filters = try profile.filters()
        let store = try storageRequired()
        var rotation = state.rotation(surface)
        let oldProfile = rotation.profile
        guard profile != oldProfile else { return }
        if try JSONSerialization.data(withJSONObject: filters, options: .sortedKeys) !=
            JSONSerialization.data(withJSONObject: oldProfile.filters(), options: .sortedKeys) {
            rotation.current?.sequenceId = 0
            rotation.current?.nextPosition = 0
        }
        rotation.profile = profile
        rotation.nextAt = Date()
        var updated = state
        updated.setRotation(rotation, for: surface)

        if surface == .desktop, state.lockScreenSlot == nil, profile.layout != oldProfile.layout,
           let source = state.current.map({ store.mediaURL($0.file) }),
           FileManager.default.fileExists(atPath: source.path) {
            busy = true
            activity = "Applying wallpaper layout…"
            defer { busy = false; activity = "" }
            let isVideo = state.current?.videoFile != nil
            let layout = isVideo && profile.layout == .tile ? .contain : profile.layout
            try await WallpaperEngine.apply(source, layout: layout) { try store.save(updated) }
        } else {
            try store.save(updated)
        }
        state = updated
        if surface == .desktop { video.configure(layout: profile.layout, muted: profile.muteVideo) }
        failures[surface] = 0
        tick()
    }

    func toggleRotation(for surface: WallpaperSurface = .desktop) {
        guard !busy, signedIn, !state.usesDesktop(surface) else { return }
        do {
            var updated = state
            var rotation = state.rotation(surface)
            rotation.enabled.toggle()
            rotation.nextAt = rotation.enabled ? Date() : nil
            updated.setRotation(rotation, for: surface)
            try storageRequired().save(updated)
            state = updated
            failures[surface] = 0
            tick()
        } catch { errorMessage = error.localizedDescription }
    }

    func setSharedConfiguration(_ shared: Bool, for surface: WallpaperSurface) {
        guard surface != .desktop, state.usesDesktop(surface) != shared else { return }
        perform("Updating \(surface.label)…") {
            var updated = self.state
            var rotation = updated.rotation(surface)
            if surface == .screenSaver {
                updated.screenSaverFollowsDesktop = shared
            } else {
                updated.lockScreenFollowsDesktop = shared
            }

            if shared, updated.current != nil {
                let (source, name, isVideo) = try self.currentSource()
                if surface == .screenSaver {
                    try await self.publishScreenSaver(source: source, name: name, isVideo: isVideo, validate: false)
                } else if let slot = updated.lockScreenSlot, self.lockCanRotate {
                    try await self.applyLockMedia(source: source, isVideo: isVideo, slot: slot, allowAuthorization: false)
                    updated.lockScreenName = name
                }
            } else if !shared {
                // Keep the current media when setting up a new, paused profile.
                // A previously running independent profile resumes when it is selected again.
                rotation.nextAt = rotation.enabled ? Date() : nil
            }

            updated.setRotation(rotation, for: surface)
            try self.storageRequired().save(updated)
            self.state = updated
            self.failures[surface] = 0
        }
    }

    func nextWallpaper(for surface: WallpaperSurface = .desktop, allowAuthorization: Bool = true) {
        guard signedIn, !busy, !state.usesDesktop(surface) else { return }
        guard online else {
            errorMessage = "Connect to the internet to download wallpaper."
            return
        }
        perform("Updating \(surface.label)…") {
            let rotation = self.state.rotation(surface)
            do {
                let lockSlot = surface == .lockScreen ? try self.checkedLockSlot() : nil
                let selected = try await self.api!.selection(profile: rotation.profile, current: rotation.current)
                let store = try self.storageRequired()
                let isVideo = selected.wallpaperType == "video"
                let suffix = selected.isGIF ? "gif" : Self.videoExtension(name: selected.name, mimeType: selected.mimeType)
                let raw = store.mediaURL("download-\(UUID().uuidString)" + (isVideo ? ".\(suffix)" : ".tmp"))
                defer { try? FileManager.default.removeItem(at: raw) }
                try await MediaDownload.fetch(selected.downloadUrl, to: raw,
                                              maxBytes: rotation.profile.maxDownloadMB * 1024 * 1024) {
                    await MainActor.run { self.online && !self.sleeping }
                }
                let media = CurrentMedia(id: selected.id, name: selected.name, file: "",
                                         changedAt: Date(), nextPosition: selected.nextPosition, sequenceId: selected.id)
                if surface == .desktop {
                    try await self.installWallpaper(source: raw, isVideo: isVideo, media: media, store: store)
                } else {
                    let source = selected.isGIF && isVideo ? store.mediaURL("converted-\(UUID().uuidString).mov") : raw
                    defer { if source != raw { try? FileManager.default.removeItem(at: source) } }
                    if source != raw { try await VideoWallpaper.encodeGIF(raw, to: source) }
                    var updated = self.state
                    if let slot = lockSlot {
                        try await self.applyLockMedia(source: source, isVideo: isVideo, slot: slot, allowAuthorization: allowAuthorization)
                        updated.lockScreenSlot = slot
                        updated.lockScreenName = media.name
                    } else {
                        try await self.publishScreenSaver(source: source, name: media.name, isVideo: isVideo, validate: true)
                    }
                    var applied = rotation
                    applied.current = media
                    applied.nextAt = rotation.enabled ? Date().addingTimeInterval(Double(rotation.profile.minutes * 60)) : nil
                    updated.setRotation(applied, for: surface)
                    try store.save(updated)
                    self.state = updated
                    if lockSlot != nil { await self.restoreDesktopPresentation() }
                }
                self.failures[surface] = 0
            } catch {
                if rotation.enabled || rotation.nextAt != nil {
                    var updated = self.state
                    var retry = rotation
                    self.failures[surface, default: 0] += 1
                    let delay = min(900.0, 30.0 * pow(2.0, Double(min(self.failures[surface, default: 1] - 1, 5))))
                    retry.nextAt = Date().addingTimeInterval(delay)
                    updated.setRotation(retry, for: surface)
                    try self.storageRequired().save(updated)
                    self.state = updated
                }
                throw error
            }
        }
    }

    func chooseLocalVideo() {
        guard signedIn, !busy else { return }
        guard let source = chooseFile(types: [.movie, .gif], button: "Use Video") else { return }
        perform("Preparing desktop video…") {
            let store = try self.storageRequired()
            let cursor = self.state.current
            let media = CurrentMedia(id: 0, name: source.lastPathComponent, file: "", changedAt: Date(),
                                     nextPosition: cursor?.nextPosition ?? 0,
                                     sequenceId: cursor?.sequenceId ?? cursor?.id ?? 0)
            try await self.installWallpaper(source: source, isVideo: true, media: media, store: store)
        }
    }

    private func installWallpaper(source: URL, isVideo: Bool, media: CurrentMedia, store: AppStorage) async throws {
        let stem = "wallpaper-\(UUID().uuidString)"
        let destination = store.mediaURL(stem + ".jpg")
        var current = media
        current.file = destination.lastPathComponent
        var installed = false
        var videoURL: URL?
        defer {
            if !installed, let videoURL { try? FileManager.default.removeItem(at: videoURL) }
        }
        if isVideo {
            let suffix = Self.videoExtension(name: source.lastPathComponent, mimeType: nil)
            let cached = store.mediaURL(stem + "-video." + (suffix == "gif" ? "mov" : suffix))
            videoURL = cached
            current.videoFile = cached.lastPathComponent
            do {
                try await Task.detached(priority: .userInitiated) {
                    if suffix == "gif" {
                        try await VideoWallpaper.encodeGIF(source, to: cached)
                    } else {
                        try FileManager.default.copyItem(at: source, to: cached)
                    }
                }.value
                current.videoSize = try await VideoWallpaper.prepare(cached, poster: destination)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                if suffix == "gif" { throw AppFailure("Couldn’t open \(media.name) as a GIF.") }
                throw AppFailure("Couldn’t play \(media.name). Choose a video that opens in QuickTime Player.")
            }
        } else {
            try await Task.detached(priority: .userInitiated) {
                try WallpaperEngine.prepare(source: source, destination: destination)
            }.value
        }

        let previousVideo = state.current?.videoFile
        var updated = state
        current.changedAt = Date()
        updated.current = current
        updated.nextAt = updated.enabled ? current.changedAt.addingTimeInterval(Double(updated.profile.minutes * 60)) : nil
        let layout = isVideo && updated.profile.layout == .tile ? .contain : updated.profile.layout
        if updated.lockScreenSlot != nil {
            try store.save(updated)
        } else {
            try await WallpaperEngine.apply(destination, layout: layout) { try store.save(updated) }
        }
        installed = true
        state = updated
        if let videoURL, let size = current.videoSize {
            video.show(videoURL, posterSize: size, layout: updated.profile.layout, muted: updated.profile.muteVideo)
        } else if updated.lockScreenSlot != nil {
            await restoreDesktopPresentation()
        } else {
            video.stop()
        }
        if let previousVideo {
            try? FileManager.default.removeItem(at: store.mediaURL(previousVideo))
        }
        loadPreview()
        if updated.usesDesktop(.screenSaver),
           updated.screenSaverFollowsDesktop == true || ScreenSaverInstaller.isInstalled {
            do {
                try await publishScreenSaver(source: videoURL ?? destination, name: current.name, isVideo: isVideo, validate: false)
            } catch {
                errorMessage = "Desktop updated. Screen saver: \(error.localizedDescription)"
            }
        }
        if updated.usesDesktop(.lockScreen), let slot = updated.lockScreenSlot, lockCanRotate {
            do {
                try await applyLockMedia(source: videoURL ?? destination, isVideo: isVideo, slot: slot, allowAuthorization: false)
                var synced = state
                synced.lockScreenName = current.name
                try store.save(synced)
                state = synced
            } catch {
                errorMessage = "Desktop updated. Lock screen: \(error.localizedDescription)"
            }
        }
    }

    private func checkedLockSlot() throws -> UUID {
        let slot = try LockScreenWallpaper.selectedSlot()
        if let previous = state.lockScreenSlot, previous != slot {
            throw AppFailure("Restore the previous EMDuah Aerial before using a different one.")
        }
        return slot
    }

    private func applyLockMedia(source: URL, isVideo: Bool, slot: UUID, allowAuthorization: Bool) async throws {
        let store = try storageRequired()
        let staged = store.mediaURL("lock-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: staged) }
        try await Task.detached(priority: .userInitiated) {
            try await LockScreenWallpaper.prepare(source, isVideo: isVideo, output: staged)
            guard try LockScreenWallpaper.selectedSlot() == slot else {
                throw AppFailure("The selected Apple Aerial changed while the file was being prepared.")
            }
            try LockScreenWallpaper.install(staged, in: slot, allowAuthorization: allowAuthorization)
        }.value
    }

    private static func videoExtension(name: String, mimeType: String?) -> String {
        let suffix = (name as NSString).pathExtension.lowercased()
        if let type = UTType(filenameExtension: suffix), type == .gif || type.conforms(to: .movie) { return suffix }
        return mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension } ?? "mov"
    }

    private func restoreDesktopPresentation() async {
        guard signedIn, let storage, let current = state.current else { return }
        if let filename = current.videoFile, let size = current.videoSize {
            let url = storage.mediaURL(filename)
            if FileManager.default.fileExists(atPath: url.path) {
                video.show(url, posterSize: size, layout: state.profile.layout, muted: state.profile.muteVideo)
                return
            }
        }
        guard state.lockScreenSlot != nil else { return }
        let url = storage.mediaURL(current.file)
        let image = await Task.detached(priority: .userInitiated) {
            WallpaperEngine.thumbnail(url, maxSize: 8192)
        }.value
        if let image, state.lockScreenSlot != nil, state.current?.file == current.file {
            video.showPhoto(image, layout: state.profile.layout)
        }
    }

    private func chooseFile(types: [UTType], button: String) -> URL? {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = types
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.prompt = button
        return picker.runModal() == .OK ? picker.url : nil
    }

    private func currentSource() throws -> (URL, String, Bool) {
        guard let current = state.current else { throw AppFailure("Choose a desktop wallpaper first.") }
        let store = try storageRequired()
        return (store.mediaURL(current.videoFile ?? current.file), current.name, current.videoFile != nil)
    }

    private func publishScreenSaver(source: URL, name: String, isVideo: Bool, validate: Bool) async throws {
        try await Task.detached(priority: .utility) {
            try await ScreenSaverInstaller.publish(source, name: name, isVideo: isVideo, validate: validate)
        }.value
        screenSaverName = name
    }

    func installScreenSaver() {
        perform("Installing screen saver…") {
            try await Task.detached(priority: .utility) { try ScreenSaverInstaller.install() }.value
            if self.state.usesDesktop(.screenSaver), self.state.current != nil {
                let (source, name, isVideo) = try self.currentSource()
                try await self.publishScreenSaver(source: source, name: name, isVideo: isVideo, validate: false)
            }
            self.surfaceNotice = "EMDuah is installed. Select it in System Settings → Screen Saver."
            self.openWallpaperSettings(screenSaver: true)
        }
    }

    func setScreenSaver(followDesktop: Bool) {
        guard !busy else { return }
        let local = followDesktop ? nil : chooseFile(types: [.image, .movie], button: "Use for Screen Saver")
        if !followDesktop && local == nil { return }
        perform("Updating screen saver…") {
            let (source, name, isVideo) = try local.map {
                ($0, $0.lastPathComponent, try $0.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .movie) == true)
            } ?? self.currentSource()
            try await self.publishScreenSaver(source: source, name: name, isVideo: isVideo, validate: !followDesktop)
            var updated = self.state
            updated.screenSaverFollowsDesktop = followDesktop
            if !followDesktop {
                var rotation = updated.rotation(.screenSaver)
                rotation.nextAt = rotation.enabled ? Date().addingTimeInterval(Double(rotation.profile.minutes * 60)) : nil
                updated.setRotation(rotation, for: .screenSaver)
            }
            try self.storageRequired().save(updated)
            self.state = updated
            self.surfaceNotice = followDesktop ? "The screen saver follows your desktop wallpaper." : "Screen saver updated."
        }
    }

    func openWallpaperSettings(screenSaver: Bool = false) {
        let pane = screenSaver ? "com.apple.ScreenSaver-Settings.extension" : "com.apple.Wallpaper-Settings.extension"
        if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) }
    }

    func setLockScreen(useDesktop: Bool) {
        guard !busy else { return }
        let slot: UUID
        do {
            slot = try checkedLockSlot()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let local = useDesktop ? nil : chooseFile(types: [.image, .movie], button: "Use on Lock Screen")
        if !useDesktop && local == nil { return }
        perform("Preparing lock screen…") {
            let (source, name, isVideo) = try local.map {
                ($0, $0.lastPathComponent, try $0.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .movie) == true)
            } ?? self.currentSource()
            let store = try self.storageRequired()
            try await self.applyLockMedia(source: source, isVideo: isVideo, slot: slot, allowAuthorization: true)
            var updated = self.state
            updated.lockScreenSlot = slot
            updated.lockScreenName = name
            updated.lockScreenFollowsDesktop = useDesktop
            if !useDesktop {
                var rotation = updated.rotation(.lockScreen)
                rotation.nextAt = rotation.enabled ? Date().addingTimeInterval(Double(rotation.profile.minutes * 60)) : nil
                updated.setRotation(rotation, for: .lockScreen)
            }
            try store.save(updated)
            self.state = updated
            await self.restoreDesktopPresentation()
            self.surfaceNotice = "Lock-screen media updated. Lock your Mac to see it."
        }
    }

    func restoreLockScreen() {
        guard let slot = state.lockScreenSlot else { return }
        perform("Restoring Apple Aerial…") {
            let store = try self.storageRequired()
            try await Task.detached(priority: .userInitiated) { try LockScreenWallpaper.restore(slot) }.value
            var updated = self.state
            updated.lockScreenSlot = nil
            updated.lockScreenName = nil
            updated.lockRotation?.enabled = false
            updated.lockRotation?.nextAt = nil
            try store.save(updated)
            self.state = updated
            self.surfaceNotice = "The original Apple Aerial was restored."
            if let current = updated.current {
                let layout = current.videoFile != nil && updated.profile.layout == .tile ? .contain : updated.profile.layout
                try await WallpaperEngine.apply(store.mediaURL(current.file), layout: layout) {}
            }
            if updated.current?.videoFile == nil { self.video.stop() }
        }
    }

    private func observeVideoEnvironment() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        videoObservers = [
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                    object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.video.updateScreens() }
            },
            workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.screenSleeping = true; self?.updateVideoSuspension() }
            },
            workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.screenSleeping = false; self?.updateVideoSuspension() }
            },
            workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.sessionInactive = true; self?.updateVideoSuspension() }
            },
            workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.sessionInactive = false; self?.updateVideoSuspension() }
            },
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.screenLocked = true; self?.updateVideoSuspension() }
            },
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.screenLocked = false; self?.updateVideoSuspension() }
            }
        ]
    }

    private func updateVideoSuspension() {
        video.suspended = sleeping || screenSleeping || sessionInactive || screenLocked
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginAtLaunch = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval {
                errorMessage = "Allow EMDuah in System Settings → General → Login Items to launch at login."
            }
        } catch {
            loginAtLaunch = SMAppService.mainApp.status == .enabled
            errorMessage = error.localizedDescription
        }
    }

    func refreshLoginStatus() { loginAtLaunch = SMAppService.mainApp.status == .enabled }

    private func loadPreview() {
        guard let current = state.current, let storage else { preview = nil; return }
        let url = storage.mediaURL(current.file)
        Task {
            let image = await Task.detached(priority: .utility) { WallpaperEngine.thumbnail(url) }.value
            // A slower previous preview cannot replace the latest wallpaper.
            guard self.state.current?.file == current.file else { return }
            self.preview = image.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    private func storageRequired() throws -> AppStorage {
        guard let storage else { throw AppFailure("Your app storage is unavailable. Relaunch EMDuah after checking disk access.") }
        return storage
    }
}
