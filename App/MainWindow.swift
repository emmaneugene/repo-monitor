import RepoMonitorCore
import SwiftUI

struct MainWindow: View {
    static let id = "main"

    @Environment(Monitor.self) private var monitor
    @Environment(Navigation.self) private var navigation
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\RepoRow.name)]
    @State private var showInspector = true

    var body: some View {
        @Bindable var navigation = navigation
        VStack(spacing: 0) {
            ProblemBanners(inset: 12)
            if monitor.rows.isEmpty {
                ContentUnavailableView {
                    Label("No Repositories", systemImage: "arrow.triangle.branch")
                } description: {
                    Text("Or drag them here from Finder.")
                } actions: {
                    Button("Add Repositories…") { Workspace.add(Workspace.chooseRepositories(), to: monitor) }
                }
            } else {
                RepoTable(rows: visibleRows, selection: $navigation.selection, sortOrder: $sortOrder)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { urls, _ in
            let folders = urls.filter(\.hasDirectoryPath)
            guard !folders.isEmpty else { return false }
            Workspace.add(folders, to: monitor)
            return true
        }
        .navigationTitle("Repo Monitor")
        .navigationSubtitle(visibleRows.count == monitor.rows.count ? (monitor.rows.count == 1 ? "1 repository" : "\(monitor.rows.count) repositories") : "\(visibleRows.count) of \(monitor.rows.count)")
        .searchable(text: $search, placement: .toolbar, prompt: "Name, path, branch or tag")
        .toolbar { toolbar }
        .inspector(isPresented: $showInspector) {
            Group {
                if let id = navigation.selection, let row = monitor.rows.first(where: { $0.id == id }) {
                    InspectorView(row: row)
                } else {
                    ContentUnavailableView("Select a Repository", systemImage: "sidebar.right")
                }
            }
            .inspectorColumnWidth(min: 280, ideal: 330, max: 520)
        }
    }

    private var visibleRows: [RepoRow] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return monitor.rows
            .filter { navigation.filter.matches($0) }
            .filter { row in
                query.isEmpty || row.id.lowercased().contains(query) || row.branchLabel.lowercased().contains(query)
                    || row.tags.contains { $0.lowercased().contains(query) }
            }
            .sorted(using: sortOrder)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            @Bindable var navigation = navigation
            Picker("Show", selection: $navigation.filter) {
                ForEach(RepoFilter.allCases, id: \.self) { filter in
                    Text(filter.label).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { Workspace.add(Workspace.chooseRepositories(), to: monitor) } label: { Label("Add…", systemImage: "plus") }
                .help("Add repositories")
            Button { monitor.syncAll() } label: { Label("Sync All", systemImage: "arrow.triangle.2.circlepath") }
                .help("Fetch, then fast-forward where safe")
            Button { showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
        }
    }
}

private struct RepoTable: View {
    @Environment(Monitor.self) private var monitor
    let rows: [RepoRow]
    @Binding var selection: RepoRow.ID?
    @Binding var sortOrder: [KeyPathComparator<RepoRow>]

    var body: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Repository", value: \.name) { row in
                HStack(spacing: 8) {
                    StatusDot(row: row)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(row.name).fontWeight(.medium).lineLimit(1)
                        if !row.tags.isEmpty {
                            Text(row.tags.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .help(row.path)
            }
            .width(min: 130, ideal: 170)

            TableColumn("Branch", value: \.branchLabel) { row in
                Text(row.branchLabel).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 70, ideal: 100)

            TableColumn("Upstream", value: \.behindCount) { row in
                Text(row.upstreamLabel).monospacedDigit()
                    .foregroundStyle(row.upstreamGone ? .orange : row.isBehind ? .blue : .primary)
            }
            .width(min: 50, ideal: 64)

            TableColumn("Remotes vs default") { row in
                Text(row.remotesLabel).monospacedDigit().lineLimit(1)
                    .foregroundStyle(row.hasError ? .red : .primary)
                    .help(row.remotesLabel)
            }
            .width(min: 110, ideal: 190)

            TableColumn("Working Tree") { row in
                Text(row.changesLabel).monospacedDigit().lineLimit(1)
                    .foregroundStyle(row.hasConflict ? .orange : row.isDirty ? .primary : .secondary)
            }
            .width(min: 60, ideal: 100)

            TableColumn("Fetched", value: \.lastFetchSortKey) { row in
                Text(relativeAge(row.lastFetchAt)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 44, ideal: 52)

            TableColumn("Policy") { row in
                Image(systemName: row.policy.symbol).foregroundStyle(.secondary).help(row.policy.label)
            }
            .width(40)
        }
        .contextMenu(forSelectionType: RepoRow.ID.self) { ids in
            if let id = ids.first, let row = monitor.rows.first(where: { $0.id == id }) {
                RepoActionsMenu(row: row)
            }
        } primaryAction: { ids in
            if let id = ids.first { Workspace.open(id, withApp: monitor.config.settings.terminalApp) }
        }
    }
}

struct RepoActionsMenu: View {
    @Environment(Monitor.self) private var monitor
    let row: RepoRow

    var body: some View {
        Button("Sync") { monitor.sync(row.id) }
        Button("Refresh") { monitor.refresh(row.id) }
        Divider()
        Button("Open in \(Workspace.appInfo(bundleID: monitor.config.settings.terminalApp)?.name ?? "Terminal")") {
            Workspace.open(row.path, withApp: monitor.config.settings.terminalApp)
        }
        Button("Open in \(Workspace.appInfo(bundleID: monitor.config.settings.editorApp)?.name ?? "Editor")") {
            Workspace.open(row.path, withApp: monitor.config.settings.editorApp)
        }
        Button("Show in Finder") { Workspace.reveal(row.path) }
        Button("Copy Path") { Workspace.copy(row.path) }
        let remotes = (row.snapshot?.remotes ?? []).compactMap { remote in browserURL(forRemote: remote.url).map { (remote.name, $0) } }
        if !remotes.isEmpty {
            Menu("Open Remote in Browser") {
                ForEach(remotes, id: \.0) { name, url in
                    Button("\(name.rawValue) — \(url.host() ?? url.absoluteString)") { Workspace.openURL(url) }
                }
            }
        }
        Divider()
        Picker("Policy", selection: Binding(get: { row.policy }, set: { monitor.setPolicy($0, for: row.id) })) {
            ForEach(SyncPolicy.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol).tag($0) }
        }
        Divider()
        Button("Remove from Repo Monitor", role: .destructive) { monitor.remove(row.id) }
    }
}
