import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct LanArkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("LanArk") {
            MainView()
                .environmentObject(appState)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1220, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    appState.selectSection(.settings)
                    Task { await AppUpdater.shared.checkForUpdates() }
                }
            }
            CommandMenu("档案库") {
                Button("刷新档案库") {
                    Task { await appState.refreshLibrary(silent: false) }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("随机发现") {
                    appState.selectSection(.random)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button("阅读历史") {
                    appState.selectSection(.history)
                }
                .keyboardShortcut("y", modifiers: .command)

                Divider()

                Button("偏好设置") {
                    appState.selectSection(.settings)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
