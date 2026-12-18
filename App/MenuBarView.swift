import RepoMonitorCore
import SwiftUI

struct MenuBarView: View {
    @Environment(Monitor.self) private var monitor
    @Environment(Navigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            ProblemBanners()
            if monitor.rows.isEmpty {
                emptyState
            } else {
                chips
                attentionList
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 340)
    }

    private var header: some View {
        HStack {
            Text(AppIdentity.name).font(.headline)
            Spacer()
            Text(statusLine).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var statusLine: String {
        var parts = [monitor.rows.count == 1 ? "1 repository" : "\(monitor.rows.count) repositories"]
        if monitor.network == .offline { parts.append("offline") }
        if monitor.network == .metered { parts.append("metered network") }
        if monitor.isLowPowerMode, monitor.config.settings.lowPower != .ignore { parts.append("Low Power Mode") }
        let fetching = monitor.rows.filter { $0.activity != .idle }.count
        if fetching > 0 { parts.append("\(fetching) active") }
        return parts.joined(separator: " · ")
    }

    private var chips: some View {
        HStack(spacing: 6) {
            chip("Attention", monitor.rows.filter(\.needsAttention).count, .attention, .orange)
            chip("Behind", monitor.rows.filter(\.isBehind).count, .behind, .blue)
            chip("Uncommitted", monitor.rows.filter(\.isDirty).count, .dirty, .yellow)
        }
    }

    private func chip(_ title: String, _ count: Int, _ filter: RepoFilter, _ color: Color) -> some View {
        Button {
            show(filter: filter, selection: nil)
        } label: {
            VStack(spacing: 1) {
                Text("\(count)").font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(count > 0 ? color : .secondary)
                Text(title).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var attentionList: some View {
        let rows = monitor.rows.filter { $0.needsAttention || $0.isDirty }
            .sorted { ($0.needsAttention ? 0 : 1, $0.name) < ($1.needsAttention ? 0 : 1, $1.name) }
        if rows.isEmpty {
            Label("Nothing needs attention", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary).font(.callout)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rows.prefix(30)) { row in
                        Button {
                            show(filter: .all, selection: row.id)
                        } label: {
                            HStack(spacing: 8) {
                                StatusDot(row: row)
                                Text(row.name).lineLimit(1)
                                Spacer()
                                Text(row.attentionReason).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .font(.callout)
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Add Repositories…") { Workspace.add(Workspace.chooseRepositories(), to: monitor) }
        }
    }

    private var footer: some View {
        HStack {
            Group {
                Button("Sync All") { monitor.syncAll() }
                    .help("Fetch, then fast-forward where safe")
            }
            .disabled(monitor.gitProblem != nil || monitor.rows.isEmpty)
            Spacer()
            Menu {
                Button("Open \(AppIdentity.name)") { show(filter: navigation.filter, selection: navigation.selection) }
                Button("Settings…") {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
                Divider()
                Button("Quit \(AppIdentity.name)") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func show(filter: RepoFilter, selection: RepoRow.ID?) {
        navigation.filter = filter
        navigation.selection = selection
        openWindow(id: MainWindow.id)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct StatusDot: View {
    let row: RepoRow

    var body: some View {
        if row.activity != .idle {
            ProgressView().controlSize(.mini).frame(width: 8, height: 8)
        } else {
            Circle().fill(row.statusColor).frame(width: 8, height: 8)
        }
    }
}

/// Shows nothing when Git and the config are fine.
struct ProblemBanners: View {
    @Environment(Monitor.self) private var monitor
    var inset: CGFloat = 0

    var body: some View {
        if monitor.gitProblem != nil || monitor.configProblem != nil {
            VStack(spacing: 6) {
                if let problem = monitor.gitProblem {
                    Banner(text: "Git unavailable: \(problem.summary)", color: .red)
                }
                if let problem = monitor.configProblem {
                    Banner(text: "Changes won’t be saved. \(problem.message)", color: .red)
                }
            }
            .padding(inset)
        }
    }
}

struct Banner: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}
