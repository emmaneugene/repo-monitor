import RepoMonitorCore
import SwiftUI

struct InspectorView: View {
    @Environment(Monitor.self) private var monitor
    let row: RepoRow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                actions
                if let error = row.inspectError {
                    Section("Problem") { ErrorText(text: error.detail) }
                }
                if let state = row.workingTree { branchSection(state) }
                if let snapshot = row.snapshot {
                    remotesSection(snapshot)
                    if let state = row.workingTree { workingTreeSection(state) }
                    CommitsSection(row: row)
                    if snapshot.worktrees.count > 1 { worktreesSection(snapshot) }
                }
                settingsSection
                logSection
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusDot(row: row)
                Text(row.name).font(.title3.weight(.semibold))
            }
            Text(abbreviatePath(row.path)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let snapshot = row.snapshot, snapshot.isShallow {
                Text("Shallow clone: counts may be inaccurate.").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var actions: some View {
        let settings = monitor.config.settings
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Sync") { monitor.sync(row.id) }
                    .help("Fetch, then fast-forward where safe")
            }
            .disabled(row.activity != .idle || row.snapshot == nil)
            HStack {
                appButton(settings.terminalApp, fallback: "Terminal")
                appButton(settings.editorApp, fallback: "Editor")
                Button { Workspace.reveal(row.path) } label: { Image(systemName: "folder") }.help("Show in Finder")
                Button { Workspace.copy(row.path) } label: { Image(systemName: "doc.on.doc") }.help("Copy path")
                Menu {
                    RepoActionsMenu(row: row)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .controlSize(.small)
    }

    private func appButton(_ bundleID: String, fallback: String) -> some View {
        let info = Workspace.appInfo(bundleID: bundleID)
        return Button { Workspace.open(row.path, withApp: bundleID) } label: {
            HStack(spacing: 4) {
                if let icon = info?.icon { Image(nsImage: icon).resizable().frame(width: 14, height: 14) }
                Text(info?.name ?? fallback)
            }
        }
        .help("Open in \(info?.name ?? fallback)")
    }

    private func branchSection(_ state: WorkingTreeState) -> some View {
        Section("Branch") {
            Field("HEAD", row.branchLabel)
            switch state.upstream {
            case .tracking(let ref, let counts):
                Field("Upstream", "\(ref)  \(aheadBehindLabel(counts) ?? "up to date")")
            case .gone(let ref):
                Field("Upstream", "\(ref) (gone)", color: .orange)
            case .none:
                Field("Upstream", "none")
            }
            if let operation = state.operation {
                Field("In progress", operation.label, color: .orange)
            }
        }
    }

    private func remotesSection(_ snapshot: RepoSnapshot) -> some View {
        Section("Remotes") {
            if snapshot.remotes.isEmpty { Text("No remotes").foregroundStyle(.secondary) }
            ForEach(snapshot.remotes, id: \.name) { remote in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(remote.name.rawValue).fontWeight(.semibold)
                            .commandClickOpens(browserURL(forRemote: remote.url))
                        if let url = browserURL(forRemote: remote.url) {
                            Button { Workspace.openURL(url) } label: { Image(systemName: "safari") }
                                .buttonStyle(.borderless).help("Open \(url.absoluteString)")
                        }
                        Spacer()
                    }
                    Text(remote.url).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
                        .commandClickOpens(browserURL(forRemote: remote.url))
                    switch remote.defaultBranch {
                    case .unknown:
                        Text("Default branch unknown").font(.caption).foregroundStyle(.secondary)
                    case .known(let comparison):
                        Field("Default", shortRef(comparison.ref))
                        if let head = comparison.head { Field("HEAD", aheadBehindLabel(head) ?? "up to date") }
                        if let local = comparison.localBranch, row.branchLabel != local.name {
                            Field("Local \(local.name)", aheadBehindLabel(local.counts) ?? "up to date")
                        }
                    }
                    if let result = row.lastFetch?.results.first(where: { $0.remote == remote.name }) {
                        FetchResultLine(result: result, date: row.lastFetch?.date)
                    }
                }
                .padding(.vertical, 2)
            }
            Field("Last fetch", row.lastFetchAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "never")
        }
    }

    private func workingTreeSection(_ state: WorkingTreeState) -> some View {
        Section("Working Tree") {
            let c = state.changes
            Field("Staged", "\(c.staged)")
            Field("Modified", "\(c.modified)")
            Field("Untracked", "\(c.untracked)")
            if c.conflicted > 0 { Field("Conflicts", "\(c.conflicted)", color: .orange) }
            Field("Stashes", "\(state.stashCount)")
            if let submodules = state.submodules {
                Field("Submodules", submodules.label(changed: c.submodules),
                      color: submodules.outOfDate + submodules.conflicted + c.submodules > 0 ? .orange : .primary)
            }
        }
    }

    private func worktreesSection(_ snapshot: RepoSnapshot) -> some View {
        Section("Worktrees") {
            ForEach(snapshot.worktrees, id: \.path) { worktree in
                HStack {
                    Text(abbreviatePath(worktree.path)).font(.caption).lineLimit(1).truncationMode(.head)
                    Spacer()
                    Text(worktree.label).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var settingsSection: some View {
        Section("Sync") {
            Picker("Policy", selection: Binding(get: { row.policy }, set: { monitor.setPolicy($0, for: row.id) })) {
                ForEach(SyncPolicy.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            Text(row.policy.help).font(.caption).foregroundStyle(.secondary)
            TagsField(row: row)
            if let sync = row.lastSync { Text(sync.summary).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var logSection: some View {
        let paths = Set([row.path] + (row.snapshot.map { [$0.path] + $0.worktrees.map(\.path) } ?? []))
        let entries = monitor.log.entries.filter { paths.contains($0.repo) }.suffix(15).reversed()
        return Section("Sync Log") {
            if entries.isEmpty { Text("No activity").font(.caption).foregroundStyle(.secondary) }
            ForEach(Array(entries)) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.date.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary).monospacedDigit()
                    Text(entry.message)
                        .foregroundStyle(entry.level == .error ? .red : entry.level == .warning ? .orange : .primary)
                        .textSelection(.enabled)
                }
                .font(.caption)
            }
        }
    }
}

private struct Section<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content
        }
    }
}

private struct Field: View {
    let label: String
    let value: String
    var color: Color = .primary

    init(_ label: String, _ value: String, color: Color = .primary) {
        self.label = label
        self.value = value
        self.color = color
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
            Text(value).foregroundStyle(color).monospacedDigit().textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout)
    }
}

private struct ErrorText: View {
    let text: String
    var body: some View {
        Text(text).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled)
    }
}

private struct FetchResultLine: View {
    let result: RemoteFetchResult
    let date: Date?

    var body: some View {
        switch result.outcome {
        case .fetched(let count):
            Text("Fetched \(fetchedAgo(date)) · \(count == 0 ? "no changes" : count == 1 ? "1 ref updated" : "\(count) refs updated")")
                .font(.caption).foregroundStyle(.secondary)
        case .fetchedWithWarning(_, let warning):
            Text(warning.message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
        case .failed(let problem):
            VStack(alignment: .leading, spacing: 2) {
                Text(problem.kind.label.prefix(1).uppercased() + problem.kind.label.dropFirst()).font(.caption.weight(.semibold)).foregroundStyle(.red)
                ErrorText(text: problem.message)
            }
        }
    }
}

private struct CommitsSection: View {
    @Environment(Monitor.self) private var monitor
    let row: RepoRow
    @State private var incoming: [CommitSummary] = []
    @State private var outgoing: [CommitSummary] = []

    var body: some View {
        if case .tracking(let ref, let counts)? = row.workingTree?.upstream, counts.ahead + counts.behind > 0 {
            Section("Commits vs \(ref)") {
                if counts.behind > 0 { list("Incoming (\(counts.behind))", incoming) }
                if counts.ahead > 0 { list("Outgoing (\(counts.ahead))", outgoing) }
            }
            .task(id: "\(row.id)|\(ref)|\(row.branchLabel)|\(String(describing: row.workingTree?.head))|\(counts.ahead)|\(counts.behind)|\(row.snapshot?.lastFetchAt?.timeIntervalSince1970 ?? 0)") {
                incoming = []
                outgoing = []
                incoming = counts.behind > 0 ? await monitor.commits(in: "HEAD..\(ref)", for: row.id) : []
                outgoing = counts.ahead > 0 ? await monitor.commits(in: "\(ref)..HEAD", for: row.id) : []
            }
        }
    }

    private func list(_ title: String, _ commits: [CommitSummary]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.medium))
            ForEach(commits) { commit in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(commit.hash).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(commit.subject).font(.caption).lineLimit(1).help("\(commit.author), \(commit.date.formatted())")
                }
            }
        }
    }
}

private struct TagsField: View {
    @Environment(Monitor.self) private var monitor
    let row: RepoRow
    @State private var text = ""

    var body: some View {
        TextField("Tags, separated by commas", text: $text)
            .textFieldStyle(.roundedBorder)
            .onSubmit { monitor.setTags(text.split(separator: ",").map(String.init), for: row.id) }
            .onAppear { text = row.tags.joined(separator: ", ") }
            .onChange(of: row.id) { text = row.tags.joined(separator: ", ") }
            .onChange(of: row.tags) { text = row.tags.joined(separator: ", ") }
    }
}

extension View {
    /// ⌘-click opens `url` in the browser; a plain click keeps its usual behavior.
    @ViewBuilder
    func commandClickOpens(_ url: URL?) -> some View {
        if let url {
            simultaneousGesture(TapGesture().modifiers(.command).onEnded { Workspace.openURL(url) })
                .help("⌘-click to open \(url.absoluteString)")
        } else {
            self
        }
    }
}

extension SubmoduleSummary {
    func label(changed: Int) -> String {
        var parts = ["\(total) total"]
        if uninitialized > 0 { parts.append("\(uninitialized) uninitialized") }
        if outOfDate > 0 { parts.append("\(outOfDate) out of date") }
        if conflicted > 0 { parts.append("\(conflicted) conflicted") }
        if changed > 0 { parts.append("\(changed) with changes") }
        return parts.joined(separator: ", ")
    }
}

extension WorktreeEntry {
    var label: String {
        var parts: [String] = []
        switch head {
        case .bare: parts.append("bare")
        case .branch(let name): parts.append(name)
        case .detached: parts.append("detached")
        }
        if isLocked { parts.append("locked") }
        if isPrunable { parts.append("prunable") }
        return parts.joined(separator: " · ")
    }
}

extension InspectError {
    var detail: String {
        switch self {
        case .missing(let path): "Folder not found: \(path)"
        case .notARepository(_, let stderr): stderr
        case .gitFailed(let command, let termination, let stderr): "git \(command)\n\(termination)\n\(stderr)"
        case .unparseable(let command): "Unexpected output from git \(command)."
        }
    }
}

extension SyncResult {
    var summary: String {
        steps.map { entry in
            switch (entry.step, entry.outcome) {
            case (.fastForward(let branch, _, let ref), .applied): "Fast-forwarded \(branch) to \(shortRef(ref))."
            case (.updateBranch(let branch, let ref), .applied): "Moved \(branch) to \(shortRef(ref)) without checking it out."
            case (.skip(_, .upToDate), _): "Up to date."
            case (.skip(let branch, let reason), _): "Skipped\(branch.map { " \($0)" } ?? ""): \(reason.explanation)."
            case (_, .failed(let message)): "Couldn’t fast-forward: \(message)"
            default: ""
            }
        }.joined(separator: " ")
    }
}
