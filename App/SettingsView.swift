import RepoMonitorCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            AppsSettings().tabItem { Label("Apps", systemImage: "app.badge") }
        }
        .frame(width: 520)
        .padding(20)
    }
}

private struct GeneralSettings: View {
    @Environment(Monitor.self) private var monitor
    @State private var loginStatus = LoginItem.status
    @State private var loginError: String?

    var body: some View {
        let settings = monitor.config.settings
        Form {
            Picker("Fetch every", selection: binding(\.fetchIntervalMinutes)) {
                ForEach([5, 10, 15, 30, 60, 120, 240], id: \.self) { Text($0 < 60 ? "\($0) minutes" : "\($0 / 60) hour\($0 == 60 ? "" : "s")").tag($0) }
            }
            Stepper("Concurrent fetches: \(settings.maxConcurrentFetches)",
                    value: binding(\.maxConcurrentFetches), in: 1...16)
            Picker("Low Power Mode", selection: binding(\.lowPower)) {
                Text("Fetch 4× less often").tag(LowPowerBehavior.slowDown)
                Text("Pause scheduled fetches").tag(LowPowerBehavior.pause)
                Text("Fetch normally").tag(LowPowerBehavior.ignore)
            }
            Toggle("Also update the default branch while on another branch",
                   isOn: binding(\.updateDefaultBranch))
            Text("Keeps `main` current while you work elsewhere. Skipped if another worktree has it checked out.")
                .font(.caption).foregroundStyle(.secondary)

            Section {
                Toggle("Launch at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { enabled in
                        loginError = LoginItem.set(enabled)
                        loginStatus = LoginItem.status
                    }
                ))
                if loginStatus == .requiresApproval {
                    HStack {
                        Text("Allow Repo Monitor in System Settings › Login Items.").font(.caption)
                        Button("Open") { LoginItem.openSystemSettings() }.controlSize(.small)
                    }
                }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }

            Section {
                LabeledContent("Git") {
                    Text(verbatim: gitDescription)
                        .textSelection(.enabled)
                }
                LabeledContent("Configuration") {
                    HStack {
                        Text(abbreviatePath(monitor.configFile.path)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Button("Show in Finder") { Workspace.reveal(monitor.configFile.path) }.controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loginStatus = LoginItem.status }
    }

    private var gitDescription: String {
        if let environment = monitor.gitEnvironment { return "\(environment.version) · \(environment.gitPath)" }
        if let problem = monitor.gitProblem { return problem.summary }
        return "…"
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { monitor.config.settings[keyPath: keyPath] },
                set: { value in monitor.updateSettings { $0[keyPath: keyPath] = value } })
    }
}

private struct AppsSettings: View {
    @Environment(Monitor.self) private var monitor

    var body: some View {
        Form {
            appRow("Terminal", keyPath: \.terminalApp)
            appRow("Editor", keyPath: \.editorApp)
            Text("Any app that opens folders works.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private func appRow(_ title: String, keyPath: WritableKeyPath<AppSettings, String>) -> some View {
        let bundleID = monitor.config.settings[keyPath: keyPath]
        let info = Workspace.appInfo(bundleID: bundleID)
        return LabeledContent(title) {
            HStack {
                if let info {
                    Image(nsImage: info.icon).resizable().frame(width: 18, height: 18)
                    Text(info.name)
                } else {
                    Text("\(bundleID) (not installed)").foregroundStyle(.red)
                }
                Button("Choose…") {
                    if let chosen = Workspace.chooseApp(prompt: "Choose your \(title.lowercased()).") {
                        monitor.updateSettings { $0[keyPath: keyPath] = chosen }
                    }
                }
            }
        }
    }
}
