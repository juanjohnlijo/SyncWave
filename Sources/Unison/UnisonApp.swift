import AppKit
import SwiftUI

/// Receives "Open With → SyncWave" / drag-onto-Dock file opens without creating new windows.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var openHandler: ((URL) -> Void)?
    static var pending: [URL] = []
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if let h = Self.openHandler { h(url) } else { Self.pending.append(url) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    static var willTerminate: (() -> Void)?
    func applicationWillTerminate(_ notification: Notification) { Self.willTerminate?() }
}

@main
struct UnisonApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("SyncWave") {
            ContentView()
                .environmentObject(model)
                .sheet(isPresented: $model.showAbout) { AboutView() }
                .frame(minWidth: 1060, minHeight: 700)
                .onAppear {
                    AppDelegate.openHandler = { url in model.load(url) }
                    if let url = AppDelegate.pending.popLast() { model.load(url) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About SyncWave") { model.showAbout = true }
            }
            CommandGroup(after: .appSettings) {
                Button("Install SyncWave Sound Output…") { DriverInstaller.confirmAndInstall() }
                Button("Remove SyncWave Sound Output…") { DriverInstaller.confirmAndUninstall() }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Audio File…") { model.openFile() }.keyboardShortcut("o")
            }
            CommandMenu("Playback") {
                Button(model.state == .playing ? "Pause" : "Play") { model.togglePlay() }.keyboardShortcut(.space, modifiers: [])
                Button("Stop") { model.stop() }.keyboardShortcut(".")
                Divider()
                Button("Sync Click Test") { model.syncTest() }.keyboardShortcut("t")
                Button("Calibrate All Speakers") { model.calibrate() }.keyboardShortcut("k")
                Button("Resynchronize") { model.resync() }.keyboardShortcut("r")
            }
        }
    }
}
