import RepoMonitorCore
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
enum Workspace {
    struct AppInfo {
        let name: String
        let icon: NSImage
    }

    static func appInfo(bundleID: String) -> AppInfo? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return AppInfo(name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""),
                       icon: NSWorkspace.shared.icon(forFile: url.path))
    }

    static func open(_ path: String, withApp bundleID: String) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            alert("App Not Found", "\(bundleID) isn’t installed. Choose another app in Settings › Apps.")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app, configuration: configuration) { _, error in
            guard let error else { return }
            Task { @MainActor in alert("Can’t Open \(path)", error.localizedDescription) }
        }
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func openURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    static func chooseApp(prompt: String) -> String? {
        let panel = NSOpenPanel()
        panel.message = prompt
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    static func chooseRepositories() -> [URL] {
        let panel = NSOpenPanel()
        panel.message = "Choose repositories. ⌘-click to select several."
        panel.prompt = "Add"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = false
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.urls : []
    }

    /// Tracks `urls` and lists any that are not Git repositories.
    static func add(_ urls: [URL], to monitor: Monitor) {
        let skipped = monitor.add(urls)
        guard !skipped.isEmpty else { return }
        let names = skipped.map { abbreviatePath($0.path) }.joined(separator: "\n")
        alert(skipped.count == 1 ? "Not a Git repository" : "Not Git repositories", names)
    }

    static func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    static func setDockVisible(_ visible: Bool) {
        if visible {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        } else if !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

/// macOS owns the login item’s state.
@MainActor
enum LoginItem {
    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static func set(_ enabled: Bool) -> String? {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
