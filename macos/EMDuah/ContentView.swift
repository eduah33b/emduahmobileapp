import SwiftUI

private enum Destination: String, CaseIterable, Identifiable {
    case home = "Home", wallpapers = "Wallpapers", account = "Account"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house"
        case .wallpapers: return "photo.on.rectangle"
        case .account: return "person.crop.circle"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var destination: Destination? = .home
    @State private var configuring: WallpaperSurface?

    var body: some View {
        Group {
            if model.signedIn {
                NavigationSplitView {
                    VStack(alignment: .leading, spacing: 24) {
                        HStack(spacing: 10) {
                            BrandMark().frame(width: 36, height: 36)
                            Text("EMDuah").font(.title3.bold())
                        }.padding([.horizontal, .top])
                        List(Destination.allCases, selection: $destination) { item in
                            Label(item.rawValue, systemImage: item.icon).tag(item)
                        }.listStyle(.sidebar)
                        Text("Your personal space.")
                            .font(.caption).foregroundStyle(.secondary).padding()
                    }.navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
                } detail: {
                    VStack(spacing: 0) {
                        if let message = model.errorMessage { ErrorBanner(message: message) { model.errorMessage = nil } }
                        switch destination ?? .home {
                        case .home: home
                        case .wallpapers: wallpapers
                        case .account: AccountView()
                        }
                    }
                    .navigationTitle(destination?.rawValue ?? "Home")
                    .toolbar {
                        if model.busy { ProgressView().controlSize(.small) }
                        if destination != .account {
                            Button { configuring = .desktop } label: { Label("Configure", systemImage: "slider.horizontal.3") }
                                .disabled(model.busy)
                        }
                    }
                }
            } else {
                SignInView()
            }
        }
        .sheet(item: $configuring) { surface in
            ProfileEditor(profile: model.state.rotation(surface).profile, surface: surface)
        }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Welcome, \(model.credentials?.name ?? "")").font(.largeTitle.bold())
                    Text("A fresh view for your desktop.").font(.title3).foregroundStyle(.secondary)
                }
                wallpaperCard
                HStack {
                    Label("Wallpapers", systemImage: "photo.on.rectangle.angled").font(.headline)
                    Spacer()
                    Button("Manage Wallpapers") { destination = .wallpapers }
                }.padding(20).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            }.padding(32).frame(maxWidth: 960)
        }
    }

    private var wallpapers: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Wallpapers").font(.largeTitle.bold())
                    Text("MediaVault images and videos for your Mac.").foregroundStyle(.secondary)
                }
                wallpaperCard
                HStack(alignment: .top, spacing: 36) {
                    summary("Rotation interval", value: "\(model.state.profile.minutes) minutes")
                    summary("Download limit", value: "\(model.state.profile.maxDownloadMB) MiB")
                    Spacer()
                }
                Button("Configure Wallpapers") { configuring = .desktop }
                    .disabled(model.busy)
                Text(model.state.lockScreenSlot == nil
                     ? "Desktop video plays while EMDuah is running. A still frame stays when you quit."
                     : "EMDuah presents desktop wallpaper while it runs. macOS retains the selected lock-screen Aerial.")
                    .font(.callout).foregroundStyle(.secondary)
                wallpaperDestinations
            }.padding(32).frame(maxWidth: 960)
        }
    }

    private var wallpaperDestinations: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let notice = model.surfaceNotice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            GroupBox("Screen Saver") {
                VStack(alignment: .leading, spacing: 10) {
                    configurationControls(.screenSaver, name: model.screenSaverName)
                    Button("Install Screen Saver") { model.installScreenSaver() }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }
            GroupBox("Lock Screen") {
                VStack(alignment: .leading, spacing: 10) {
                    if LockScreenWallpaper.supported {
                        configurationControls(.lockScreen, name: model.state.lockScreenName)
                        if model.state.lockScreenSlot == nil {
                            Text("Select one downloaded Apple Aerial in Wallpaper Settings before the first lock-screen update.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        HStack {
                            if model.state.usesDesktop(.lockScreen) {
                                Button("Apply Desktop to Lock Screen") { model.setLockScreen(useDesktop: true) }
                                    .disabled(model.state.current == nil)
                            }
                            Button("Wallpaper Settings") { model.openWallpaperSettings() }
                        }
                        if model.state.lockScreenSlot != nil {
                            Button("Restore Apple Aerial") { model.restoreLockScreen() }
                        }
                    } else {
                        Text("Lock-screen Aerial replacement is available on Sonoma and Sequoia.")
                            .foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }
        }.disabled(model.busy)
    }

    private func configurationControls(_ surface: WallpaperSurface, name: String?) -> some View {
        let rotation = model.state.rotation(surface)
        let shared = model.state.usesDesktop(surface)
        return VStack(alignment: .leading, spacing: 10) {
            Toggle("Share Desktop configuration", isOn: Binding(
                get: { model.state.usesDesktop(surface) },
                set: { model.setSharedConfiguration($0, for: surface) }
            ))
            if let name { Text(name).font(.headline).lineLimit(1) }
            if !shared {
                Text(model.rotationStatus(surface) + " • Every \(rotation.profile.minutes) min")
                    .foregroundStyle(.secondary).monospacedDigit()
                HStack {
                    Button("Configure \(surface.label)") { configuring = surface }
                    Button(rotation.enabled ? "Pause Rotation" : "Start Rotation") { model.toggleRotation(for: surface) }
                    Button("Next \(surface.label)") { model.nextWallpaper(for: surface) }
                }
            }
        }
    }

    private var wallpaperCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Rectangle().fill(Color(nsColor: .underPageBackgroundColor))
                if let image = model.preview {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 44, weight: .ultraLight))
                        Text("Make room for a new view").font(.title3)
                        Text("Choose your filters, then start rotation.").foregroundStyle(.secondary)
                    }.padding()
                }
            }
            .frame(height: 290).clipped()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.state.current?.name ?? "Desktop wallpaper").font(.headline).lineLimit(1)
                        HStack(spacing: 8) {
                            Circle().fill(model.state.enabled ? Color.green : Color.secondary).frame(width: 6, height: 6)
                            Text(model.status).monospacedDigit()
                            if let current = model.state.current {
                                Text("·")
                                Text(current.changedAt, style: .relative)
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.state.enabled ? "Pause" : "Start Rotation") { model.toggleRotation() }
                        .buttonStyle(.borderedProminent)
                    Button { model.nextWallpaper() } label: { Label("Next", systemImage: "forward.end") }
                }.disabled(model.busy)
            }.padding(20)
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.quaternary))
    }

    private func summary(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium))
        }
    }
}

struct BrandMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Color.primary)
            Text("E").font(.system(size: 24, weight: .bold, design: .serif)).foregroundStyle(Color(nsColor: .windowBackgroundColor))
        }.accessibilityLabel("EMDuah")
    }
}

struct ErrorBanner: View {
    let message: String
    var dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text(message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss message")
        }.font(.callout).padding(14).background(Color.orange.opacity(0.09))
    }
}

private struct SignInView: View {
    @EnvironmentObject private var model: AppModel
    @State private var base = "https://mediavault.emduah.xyz"
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 24) {
                BrandMark().frame(width: 64, height: 64)
                Spacer()
                Text("Your space.\nA fresh perspective.").font(.system(size: 38, weight: .medium, design: .serif))
                Text("Your MediaVault, at home on your Mac.")
                    .font(.title3).foregroundStyle(.secondary)
                Spacer()
                Text("EMDUAH FOR MAC").font(.caption.weight(.medium)).tracking(3)
            }
            .padding(42).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Welcome back").font(.title.bold())
                    Text("Sign in with your verified EMDuah account.").foregroundStyle(.secondary)
                }
                if let message = model.errorMessage { ErrorBanner(message: message) { model.errorMessage = nil } }
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Email", text: $email)
                    SecureField("Password", text: $password).textContentType(.password)
                        .onSubmit(signIn)
                    DisclosureGroup("Server address") {
                        TextField("HTTPS server", text: $base).padding(.top, 8)
                    }.font(.callout)
                }.textFieldStyle(.roundedBorder).controlSize(.large)
                Button(action: signIn) {
                    HStack {
                        Spacer()
                        if model.busy { ProgressView().controlSize(.small) }
                        Text(model.busy ? "Connecting…" : "Sign In")
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.busy || email.isEmpty || password.isEmpty)
                Button("Forgot your password?") { model.recoverPassword(base: base) }
                    .buttonStyle(.link).disabled(model.busy)
            }.padding(42).frame(maxWidth: 450)
        }
    }

    private func signIn() {
        guard !email.isEmpty, !password.isEmpty, !model.busy else { return }
        model.signIn(base: base, email: email, password: password)
        password = ""
    }
}

private struct AccountView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var signingOut = false
    @State private var revoking: DeviceSession?

    var body: some View {
        Form {
            Section("Your account") {
                LabeledContent("Name", value: model.credentials?.name ?? "")
                LabeledContent("Server", value: model.credentials?.baseURL ?? "")
                if let devices = model.devices { LabeledContent("Email", value: devices.email) }
                Button("Sign Out", role: .destructive) { signingOut = true }
            }
            Section {
                Toggle("Launch EMDuah at login", isOn: Binding(get: { model.loginAtLaunch }, set: model.setLaunchAtLogin))
                Text("Keep EMDuah running in the menu bar to rotate wallpaper. Quitting the app stops rotation until it opens again.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: { Text("On this Mac") }
            Section {
                if let devices = model.devices {
                    ForEach(devices.sessions) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(device.deviceName).font(.headline)
                                if device.current { Text("This Mac").font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if !device.current {
                                Button("Revoke", role: .destructive) { revoking = device }
                            }
                        }.padding(.vertical, 4)
                    }
                }
                Button("Refresh Devices") { model.loadDevices() }
            } header: { Text("Signed-in devices") }
        }
        .formStyle(.grouped).disabled(model.busy)
        .task { model.loadDevices(); model.refreshLoginStatus() }
        .onChange(of: scenePhase) { phase in if phase == .active { model.refreshLoginStatus() } }
        .confirmationDialog("Sign out of this Mac?", isPresented: $signingOut) {
            Button("Sign Out", role: .destructive) { model.signOut() }
        } message: { Text("Rotation pauses and this Mac’s session is revoked.") }
        .confirmationDialog("Revoke \(revoking?.deviceName ?? "device")?", isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
                Button("Revoke Device", role: .destructive) {
                    if let device = revoking { model.revokeDevice(device.id) }
                    revoking = nil
                }
            }
    }
}
