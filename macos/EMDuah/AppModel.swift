import AppKit
import Combine
import Network
import ServiceManagement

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
    private var storage: AppStorage?
    private var api: VaultAPI?
    private let monitor = NWPathMonitor()
    private var timer: AnyCancellable?
    private var wakeObserver: NSObjectProtocol?
    private var failures = 0
    private var sleeping = false
    private var sleepObserver: NSObjectProtocol?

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
            if credentials == nil, state.enabled || state.nextAt != nil {
                state.enabled = false
                state.nextAt = nil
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
                self?.tick()
            }
        }
        sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.sleeping = true }
        }
        if credentials != nil { refreshOptions() }
    }

    var signedIn: Bool { credentials != nil }

    var status: String {
        if busy, !activity.isEmpty { return activity }
        if !signedIn { return "Sign in to start" }
        if !state.enabled && state.nextAt == nil { return "Rotation paused" }
        if !online { return "Waiting for internet" }
        guard let next = state.nextAt else { return "Ready to rotate" }
        let seconds = max(0, Int(next.timeIntervalSince(now)))
        if seconds == 0 { return "Update due" }
        if !state.enabled { return "Wallpaper update pending" }
        return "Next in \(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }

    private func tick() {
        now = Date()
        guard !sleeping, state.enabled || state.nextAt != nil, signedIn, online, !busy,
              state.nextAt == nil || state.nextAt! <= now else { return }
        nextWallpaper()
    }

    // Every authenticated action passes this gate, so token rotation cannot race sign-out or another request.
    private func perform(_ label: String, operation: @escaping () async throws -> Void) {
        guard !busy, api != nil, storage != nil else { return }
        busy = true
        activity = label
        errorMessage = nil
        Task {
            defer {
                credentials = api?.credentials
                if credentials == nil {
                    state.enabled = false
                    state.nextAt = nil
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
            updated.enabled = false
            updated.nextAt = nil
            try self.storage!.save(updated)
            self.state = updated
        }
    }

    func saveProfile(_ profile: Profile) async throws {
        guard !busy else { throw AppFailure("Wait for the current update to finish.") }
        let filters = try profile.filters()
        let store = try storageRequired()
        let oldProfile = state.profile
        guard profile != oldProfile else { return }
        var updated = state
        // A filter edit begins a new pass while keeping the currently applied image.
        if try JSONSerialization.data(withJSONObject: filters, options: .sortedKeys) !=
            JSONSerialization.data(withJSONObject: oldProfile.filters(), options: .sortedKeys) {
            updated.current?.sequenceId = 0
            updated.current?.nextPosition = 0
        }

        updated.profile = profile
        // A due date while paused represents a single pending configuration update.
        updated.nextAt = Date()

        if profile.layout != oldProfile.layout,
           let source = state.current.map({ store.mediaURL($0.file) }),
           FileManager.default.fileExists(atPath: source.path) {
            busy = true
            activity = "Applying wallpaper layout…"
            defer { busy = false; activity = "" }
            try await WallpaperEngine.apply(source, layout: profile.layout) { try store.save(updated) }
        } else {
            try store.save(updated)
        }
        state = updated
        failures = 0
        tick()
    }

    func toggleRotation() {
        guard !busy, signedIn else { return }
        do {
            var updated = state
            updated.enabled.toggle()
            updated.nextAt = updated.enabled ? Date() : nil
            try storageRequired().save(updated)
            state = updated
            failures = 0
            tick()
        } catch { errorMessage = error.localizedDescription }
    }

    func nextWallpaper() {
        guard signedIn, !busy else { return }
        guard online else {
            errorMessage = "Connect to the internet to download a wallpaper."
            return
        }
        perform("Updating wallpaper…") {
            do {
                let selected = try await self.api!.selection(profile: self.state.profile, current: self.state.current)
                let store = try self.storageRequired()
                let raw = store.mediaURL("download-\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: raw) }
                try await MediaDownload.fetch(selected.downloadUrl, to: raw,
                                              maxBytes: self.state.profile.maxDownloadMB * 1024 * 1024) {
                    await MainActor.run { self.online && !self.sleeping }
                }
                let filename = "wallpaper-\(UUID().uuidString).jpg"
                let destination = store.mediaURL(filename)
                // Image decoding and file writes run away from the UI thread.
                try await Task.detached(priority: .userInitiated) {
                    try WallpaperEngine.prepare(source: raw, destination: destination)
                }.value
                var updated = self.state
                updated.current = CurrentMedia(id: selected.id, name: selected.name, file: filename,
                                               changedAt: Date(), nextPosition: selected.nextPosition, sequenceId: selected.id)
                updated.nextAt = updated.enabled ? Date().addingTimeInterval(Double(updated.profile.minutes * 60)) : nil
                try await WallpaperEngine.apply(destination, layout: updated.profile.layout) { try store.save(updated) }
                self.state = updated
                self.loadPreview()
                self.failures = 0
                // Keep past applied files because an inactive Space may still refer to them.
            } catch {
                self.failures += 1
                if self.state.enabled || self.state.nextAt != nil {
                    var retry = self.state
                    let delay = min(900.0, 30.0 * pow(2.0, Double(min(self.failures - 1, 5))))
                    retry.nextAt = Date().addingTimeInterval(delay)
                    try self.storageRequired().save(retry)
                    self.state = retry
                }
                throw error
            }
        }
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
