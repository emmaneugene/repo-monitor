import AppKit
import RepoMonitorCore
import SwiftUI

/// Debug builds run beside an installed release, so they have their own bundle ID
/// and name (set in the Xcode project) and their own config folder.
enum AppIdentity {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Repo Monitor"
    #if DEBUG
    static let supportFolder = "repo-monitor-dev"
    static let isDevelopment = true
    #else
    static let supportFolder = "repo-monitor"
    static let isDevelopment = false
    #endif
}

@main
struct RepoMonitorApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(delegate.monitor)
                .environment(delegate.navigation)
        } label: {
            MenuBarLabel(monitor: delegate.monitor, delegate: delegate)
        }
        .menuBarExtraStyle(.window)

        Window(AppIdentity.name, id: MainWindow.id) {
            MainWindow()
                .environment(delegate.monitor)
                .environment(delegate.navigation)
                .onAppear { Workspace.setDockVisible(true) }
                .onDisappear { Workspace.setDockVisible(false) }
        }
        .defaultSize(width: 1320, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Repositories…") { Workspace.add(Workspace.chooseRepositories(), to: delegate.monitor) }
                    .keyboardShortcut("o")
            }
            CommandMenu("Repositories") {
                Button("Refresh All") { delegate.monitor.refreshAll() }.keyboardShortcut("r")
                Button("Sync All") { delegate.monitor.syncAll() }.keyboardShortcut("s", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(delegate.monitor)
                .onDisappear { Workspace.setDockVisible(false) }
        }
    }
}

struct MenuBarLabel: View {
    let monitor: Monitor
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let attention = monitor.rows.filter(\.needsAttention).count
        Group {
            if attention > 0 {
                Image(systemName: monitor.rows.contains(where: \.hasError) ? "exclamationmark.triangle" : "arrow.triangle.branch")
                Text("\(attention)")
            } else {
                Image(systemName: "arrow.triangle.branch")
            }
            if AppIdentity.isDevelopment { Text("dev") }
        }
        .task { delegate.openMainWindow = { openWindow(id: MainWindow.id) } }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let monitor = Monitor(directory: ConfigStore.defaultDirectory(folder: AppIdentity.supportFolder))
    let navigation = Navigation()
    /// Set by the menu bar label, which exists even when every window is closed.
    var openMainWindow: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [monitor] _ in
            MainActor.assumeIsolated { monitor.systemDidWake() }
        }
        Task {
            await monitor.start()
            if monitor.config.repos.isEmpty { showMainWindow() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainWindow()
        return false
    }

    private func showMainWindow() {
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
@Observable
final class Navigation {
    var filter: RepoFilter = .all
    var selection: RepoRow.ID?
}

enum RepoFilter: Hashable, CaseIterable {
    case all, attention, behind, dirty

    func matches(_ row: RepoRow) -> Bool {
        switch self {
        case .all: true
        case .attention: row.needsAttention
        case .behind: row.isBehind
        case .dirty: row.isDirty
        }
    }

    var label: String {
        switch self {
        case .all: "All"
        case .attention: "Needs Attention"
        case .behind: "Behind"
        case .dirty: "Uncommitted"
        }
    }
}
