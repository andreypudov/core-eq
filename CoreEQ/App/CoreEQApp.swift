import SwiftUI

@main
struct CoreEQApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // CoreEQ is a menu bar app (LSUIElement); the main window is managed
        // by AppDelegate so it can be opened from the status item menu.
        //
        // This scene is the standard Settings window, and where the menu bar
        // comes from. The menu bar shows only while the main window is open (see
        // `DockPresence`), so the status menu opens Settings too.
        Settings {
            SettingsView()
        }
        .commands { EqualizerCommands() }
    }
}
