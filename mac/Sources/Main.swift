import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static let model = AppModel()
    func applicationDidFinishLaunching(_ n: Notification) { NSApp.setActivationPolicy(.regular); NSApp.activate(); MainActor.assumeIsolated { Self.model.launch()
#if TESTING
        SelfTest.run(Self.model)
#endif
    } }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let n = Self.model.sessions.filter { $0.state == .connected }.count
            let on = Self.model.localRunning.count
            if on > 0 { return Self.model.confirm("Quit VM Deck?", "\(on) VM(s) on this Mac keep running in the background, using memory. Shut them down first if you don't want that.", "Quit") ? .terminateNow : .terminateCancel }
            return n == 0 || Self.model.confirm("Quit VM Deck?", "This disconnects \(n) open session(s). The VMs keep running.", "Quit") ? .terminateNow : .terminateCancel
        }
    }
    func applicationWillTerminate(_ n: Notification) { MainActor.assumeIsolated { Self.model.sessions.forEach { $0.shutdown() }; Self.model.cancelSignIn() } }
}

@main struct AzureVMDeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var app = AppDelegate.model
    var body: some Scene {
        Window("VM Deck", id: "main") { ContentView().environmentObject(app).frame(minWidth: 900, minHeight: 520) }
            .defaultSize(width: 1280, height: 800)
            .commands {
                CommandGroup(replacing: .appInfo) { Button("About VM Deck") { app.present(.about) } }
                CommandGroup(replacing: .newItem) { Button("New VM on This Mac...") { app.newLocalVM() }.keyboardShortcut("n"); Button("Add a Computer...") { app.present(.computer(nil)) }.keyboardShortcut("n", modifiers: [.command, .shift]) }
                CommandMenu("VM") {
                    Button("Refresh") { app.refresh() }.keyboardShortcut("r")
                    Button("Connect") { app.connectSelected() }.keyboardShortcut(.return)
                    Divider()
                    Button("Start") { app.power("start", "Start") }
                    Button("Stop (Deallocate)") { app.power("deallocate", "Stop") }
                    Button("Restart") { app.power("restart", "Restart") }
                    Divider()
                    Button("Connection Settings...") { editSelected(app) }
                    Toggle("Favorites Only", isOn: $app.favOnly)
                    Toggle("Open Side by Side", isOn: $app.sideBySide)
                }
            }
    }
}
