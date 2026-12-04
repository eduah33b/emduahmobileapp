import SwiftUI

struct ProfileEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var profile: Profile
    var surface: WallpaperSurface = .desktop
    @State private var error: String?
    @State private var discard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(surface == .desktop ? "Configure Wallpapers" : "Configure \(surface.label)").font(.title2.bold())
                    Text("MediaVault filters and rotation settings").foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(24)
            Divider()
            if let error { ErrorBanner(message: error) { self.error = nil } }
            Form {
                Section("Media") {
                    Picker("Media type", selection: $profile.media) {
                        ForEach(WallpaperMedia.allCases, id: \.self) { media in
                            Text(media.label).tag(media)
                        }
                    }
                    optionPicker("Bucket", value: $profile.bucket, options: model.options?.buckets ?? [])
                    Picker("Order", selection: $profile.sort) {
                        ForEach(model.options?.sorts ?? ["random", "r2_modified_desc", "r2_modified_asc", "rating_desc", "filename_asc"], id: \.self) { sort in
                            Text(sortName(sort)).tag(sort)
                        }
                    }
                    Picker("Minimum rating", selection: $profile.minimumRating) {
                        Text("Any rating").tag(0)
                        ForEach(1...5, id: \.self) { Text("\($0) stars and above").tag($0) }
                    }
                    TextField("Path search", text: $profile.path, prompt: Text("Search terms, with -term exclusions"))
                    TextField("Modified from", text: $profile.dateFrom, prompt: Text("YYYY-MM-DD"))
                    TextField("Modified through", text: $profile.dateTo, prompt: Text("YYYY-MM-DD"))
                    Toggle("Favorites only", isOn: $profile.favoritesOnly)
                }
                if surface == .desktop {
                    Section("Display") {
                        Picker("Wallpaper layout", selection: $profile.layout) {
                            ForEach(WallpaperLayout.allCases, id: \.self) { layout in
                                Text(layout.label).tag(layout)
                            }
                        }
                        if profile.media != .images || model.state.current?.videoFile != nil {
                            Toggle("Mute desktop videos", isOn: $profile.muteVideo)
                        }
                        if profile.layout == .tile && (profile.media != .images || model.state.current?.videoFile != nil) {
                            Text("Videos use Fit with this layout.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if profile.layout == .dynamic {
                            Text("Chooses a layout for each display based on the media size and shape.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Schedule and downloads") {
                    TextField("Interval in minutes", value: $profile.minutes, format: .number.grouping(.never))
                    Text("1 minute to 7 days (10,080 minutes)").font(.caption).foregroundStyle(.secondary)
                    TextField("Download limit in MiB", value: $profile.maxDownloadMB, format: .number.grouping(.never))
                    Text("1–1024 MiB per file").font(.caption).foregroundStyle(.secondary)
                }
                Section("Advanced filters") {
                    TextField("Directory", text: $profile.directory)
                    optionPicker("Tag", value: $profile.tag, options: model.options?.tags ?? [])
                    optionPicker("Category", value: $profile.category, options: model.options?.categories ?? [])
                    TextField("Shuffle seed", text: $profile.seed)
                    Text("The same seed and filters produce the same shuffle sequence. Editing media filters starts a new pass.")
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Additional MediaVault filters") {
                        TextEditor(text: $profile.extraJSON).font(.system(.body, design: .monospaced))
                            .frame(height: 90).border(.quaternary)
                    }
                    Button("Refresh Filter Options") { model.refreshOptions() }.disabled(model.busy)
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") {
                    if profile != model.state.rotation(surface).profile { discard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button("Save Changes") {
                    Task {
                        do { try await model.saveProfile(profile, for: surface); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(model.busy)
            }.padding(20)
        }
        .frame(width: 660, height: 720)
        .interactiveDismissDisabled(profile != model.state.rotation(surface).profile)
        .confirmationDialog("Discard your changes?", isPresented: $discard) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private func optionPicker(_ title: String, value: Binding<Int>, options: [VaultOption]) -> some View {
        Picker(title, selection: value) {
            Text("All").tag(0)
            if value.wrappedValue != 0, !options.contains(where: { $0.id == value.wrappedValue }) {
                Text("Saved selection (\(value.wrappedValue))").tag(value.wrappedValue)
            }
            ForEach(options) { option in Text(option.name).tag(option.id) }
        }
    }

    private func sortName(_ sort: String) -> String {
        switch sort {
        case "random": return "Stable shuffle"
        case "r2_modified_desc": return "Newest modified first"
        case "r2_modified_asc": return "Oldest modified first"
        case "rating_desc": return "Highest rated first"
        case "filename_asc": return "Filename A–Z"
        case "filename_desc": return "Filename Z–A"
        case "path_asc": return "Path A–Z"
        default: return sort.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
