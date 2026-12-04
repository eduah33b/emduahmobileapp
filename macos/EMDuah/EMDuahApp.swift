import SwiftUI
import AppKit

@main
struct EMDuahApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("EMDuah", id: "main") {
            ContentView().environmentObject(model)
                .frame(minWidth: 800, minHeight: 600)
        }
        .defaultSize(width: 1040, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Next Wallpaper") { model.nextWallpaper() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!model.signedIn || model.busy)
            }
        }
        MenuBarExtra("EMDuah", systemImage: "photo.on.rectangle.angled") {
            MenuContent().environmentObject(model)
        }
    }
}

private struct MenuContent: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("EMDuah").font(.headline)
        Text(model.status)
        if let current = model.state.current { Text(current.name).lineLimit(1) }
        Divider()
        Button("Next Wallpaper") { model.nextWallpaper() }
            .disabled(!model.signedIn || model.busy)
        Button(model.state.enabled ? "Pause Rotation" : "Start Rotation") { model.toggleRotation() }
            .disabled(!model.signedIn || model.busy)
        Divider()
        Button("Open EMDuah") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit EMDuah") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
