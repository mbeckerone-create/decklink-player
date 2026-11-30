import SwiftUI
import AppKit

@main
struct DeckLinkPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = PlayerModel()

    var body: some Scene {
        Window("DeckLink Player", id: "main") {
            ContentView()
                .environmentObject(model)
                .onReceive(NotificationCenter.default.publisher(for: .openVideoFile)) { note in
                    if let url = note.object as? URL { model.open(url) }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { model.openPanel() }
                    .keyboardShortcut("o")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Don't restore stale text-field contents from the last session; the layout is saved separately.
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (e.g. `swift run`).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Files opened from Finder ("Open With", drag onto Dock icon).
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        // Give the window a moment to exist on cold launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(name: .openVideoFile, object: url)
        }
    }
}

extension Notification.Name {
    static let openVideoFile = Notification.Name("DeckLinkPlayer.openVideoFile")
}
