import Foundation
import Network
import Observation

public enum NetworkState: Sendable, Equatable {
    case unknown
    case offline
    case online
    /// Expensive or constrained (hotspot, Low Data Mode): scheduled fetches pause.
    case metered
}

/// The app's live model. Repositories sharing a Git directory share one
/// serial lane, so a fetch and a fast-forward never overlap; separate
/// limiters bound fetches and status reads.
@MainActor
@Observable
public final class Monitor {
    public private(set) var rows: [RepoRow] = []
    public private(set) var config = RepoMonitorConfig()
    public private(set) var configProblem: ConfigError?
    public private(set) var gitEnvironment: GitEnvironment?
    public private(set) var gitProblem: GitEnvironmentError?
    public private(set) var network = NetworkState.unknown
    public private(set) var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    public let log: SyncLog

    public var configFile: URL { store.fileURL }

    @ObservationIgnored private let store: ConfigStore
    @ObservationIgnored private var services: Services?
    @ObservationIgnored private var refreshing: Set<String> = []
    @ObservationIgnored private var refreshAgain: Set<String> = []
    @ObservationIgnored private var refreshTimers: Set<String> = []
    @ObservationIgnored private var refreshCost: [String: Duration] = [:]
    @ObservationIgnored private var lanes: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var fetchesInFlight: Set<String> = []
    @ObservationIgnored private var schedules: [String: Schedule] = [:]
    @ObservationIgnored private var suspendedUntil = Date.distantPast
    @ObservationIgnored private var scheduledGroups: Set<String> = []
    /// Canonical (symlink-resolved) roots, because FSEvents reports resolved paths.
    @ObservationIgnored private var watchIndex: [(root: String, rowID: String)] = []
    @ObservationIgnored private lazy var fileEvents = FileEventStream { [weak self] in self?.handle($0) }
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let statusLimiter = AsyncLimiter(limit: 8)
    @ObservationIgnored private let fetchLimiter = AsyncLimiter(limit: 4)
    @ObservationIgnored private var started = false

    private struct Services {
        let inspector: RepoInspector
        let fetcher: Fetcher
        let sync: SafeSync
    }

    private struct Schedule {
        var lastAttempt: Date?
        var consecutiveFailures = 0
        var authenticationFailures = 0
    }

    /// Scheduled fetches stop for a group after this many authentication failures in a row,
    /// until a manual fetch.
    private static let authenticationFailureLimit = 3
    private static let wakeGrace: TimeInterval = 30
    private static let tick: Duration = .seconds(30)

    public init(directory: URL = ConfigStore.defaultDirectory()) {
        store = ConfigStore(directory: directory)
        log = SyncLog(directory: directory)
    }

    // MARK: Lifecycle

    public func start() async {
        guard !started else { return }
        started = true
        switch await GitEnvironment.resolve() {
        case .success(let environment):
            gitEnvironment = environment
            let git = GitRunner(environment: environment)
            services = Services(inspector: RepoInspector(git: git), fetcher: Fetcher(git: git), sync: SafeSync(git: git))
        case .failure(let problem):
            gitProblem = problem
        }
        loadConfig()
        store.watch { [weak self] in self?.reloadConfig() }
        startNetworkMonitor()
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
        rebuildRows()
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tick)
                self?.runScheduledFetches()
            }
        }
    }

    /// Gives the network time to reconnect after wake.
    public func systemDidWake() {
        suspendedUntil = Date().addingTimeInterval(Self.wakeGrace)
        for row in rows { refresh(row.id) }
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let state: NetworkState = switch path.status {
            case .satisfied: path.isExpensive || path.isConstrained ? .metered : .online
            default: .offline
            }
            Task { @MainActor in
                guard let self, self.network != state else { return }
                let cameOnline = state == .online && self.network != .unknown
                self.network = state
                if cameOnline { self.runScheduledFetches() }
            }
        }
        pathMonitor.start(queue: .main)
    }

    // MARK: Config

    private func loadConfig() {
        switch store.load() {
        case .success(let loaded):
            config = loaded
            configProblem = nil
        case .failure(let problem):
            configProblem = problem
        }
        Task { await fetchLimiter.setLimit(config.settings.maxConcurrentFetches) }
    }

    private func reloadConfig() {
        loadConfig()
        rebuildRows()
    }

    /// Never overwrites an unreadable config.
    private func mutateConfig(_ change: (inout RepoMonitorConfig) -> Void) {
        guard configProblem == nil else { return }
        var updated = config
        change(&updated)
        guard updated != config else { return }
        switch store.save(updated) {
        case .success:
            config = updated
            Task { await fetchLimiter.setLimit(updated.settings.maxConcurrentFetches) }
            rebuildRows()
        case .failure(let problem) where problem.kind == .changedOnDisk:
            reloadConfig()
        case .failure(let problem):
            configProblem = problem
        }
    }

    /// Tracks each URL that is a Git repository and returns the ones that are not.
    @discardableResult
    public func add(_ urls: [URL]) -> [URL] {
        let repos = urls.filter { isRepository($0.standardizedFileURL.path) }
        mutateConfig { config in
            for url in repos {
                let path = url.standardizedFileURL.path
                if !config.repos.contains(where: { expandPath($0.path) == path }) {
                    config.repos.append(TrackedRepo(path: abbreviatePath(path)))
                }
            }
        }
        return urls.filter { !repos.contains($0) }
    }

    public func remove(_ id: String) {
        mutateConfig { $0.repos.removeAll { expandPath($0.path) == id } }
    }

    public func setPolicy(_ policy: SyncPolicy, for id: String) {
        updateRepo(id) { $0.policy = policy }
    }

    public func setTags(_ tags: [String], for id: String) {
        let cleaned = Set(tags.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        updateRepo(id) { $0.tags = cleaned.sorted() }
    }

    public func updateSettings(_ change: (inout AppSettings) -> Void) {
        mutateConfig { change(&$0.settings) }
    }

    private func updateRepo(_ id: String, _ change: (inout TrackedRepo) -> Void) {
        mutateConfig { config in
            if let index = config.repos.firstIndex(where: { expandPath($0.path) == id }) { change(&config.repos[index]) }
        }
    }

    // MARK: Rows

    /// Matches rows to `config.repos`, keeping known status and refreshing new rows.
    private func rebuildRows() {
        let existing = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var seen: Set<String> = []
        rows = config.repos.compactMap { repo -> RepoRow? in
            let path = expandPath(repo.path)
            guard seen.insert(path).inserted else { return nil }
            var row = existing[path] ?? RepoRow(id: path, policy: repo.policy, tags: repo.tags)
            row.policy = repo.policy
            row.tags = repo.tags
            return row
        }.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        updateWatchedPaths()
        for row in rows where existing[row.id] == nil { refresh(row.id) }
    }

    private func isRepository(_ path: String) -> Bool {
        let manager = FileManager.default
        if manager.fileExists(atPath: path + "/.git") { return true }
        return ["HEAD", "objects", "refs"].allSatisfy { manager.fileExists(atPath: path + "/" + $0) }
    }

    private func updateWatchedPaths() {
        watchIndex = rows.flatMap { row -> [(root: String, rowID: String)] in
            var roots = [row.id]
            if let snapshot = row.snapshot { roots += [snapshot.gitDir, snapshot.commonDir] }
            return Set(roots.map(canonicalPath)).map { ($0, row.id) }
        }
        let candidates = Set(watchIndex.map(\.root))
            .filter { FileManager.default.fileExists(atPath: $0) }
        let minimal = candidates.filter { path in !candidates.contains { $0 != path && isInside(path, $0) } }
        fileEvents.watch(Array(minimal))
    }

    // MARK: Status

    public func refresh(_ id: String) {
        guard let services else { return }
        if refreshing.contains(id) {
            refreshAgain.insert(id)
            return
        }
        refreshing.insert(id)
        let limiter = statusLimiter
        Task {
            let started = ContinuousClock.now
            let result = await limiter.run { await services.inspector.inspect(URL(fileURLWithPath: id)) }
            refreshCost[id] = ContinuousClock.now - started
            refreshing.remove(id)
            apply(result, to: id)
            if refreshAgain.remove(id) != nil { refresh(id) }
        }
    }

    public func refreshAll() {
        for row in rows { refresh(row.id) }
    }

    private func apply(_ result: Result<RepoSnapshot, InspectError>, to id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let hadSnapshot = rows[index].snapshot != nil
        switch result {
        case .success(let snapshot):
            rows[index].inspection = .loaded(snapshot)
            if schedules[snapshot.commonDir]?.lastAttempt == nil {
                schedules[snapshot.commonDir, default: Schedule()].lastAttempt = snapshot.lastFetchAt
            }
            if !hadSnapshot { updateWatchedPaths() }
        case .failure(let error):
            rows[index].inspection = .failed(error)
        }
    }

    /// Slow repos wait longer, so a busy build cannot keep git running.
    private func scheduleRefresh(_ id: String) {
        guard !refreshTimers.contains(id) else { return }
        refreshTimers.insert(id)
        let cost = refreshCost[id]?.timeInterval ?? 0.1
        let delay = min(30, max(0.5, cost * 4))
        Task {
            try? await Task.sleep(for: .seconds(delay))
            refreshTimers.remove(id)
            refresh(id)
        }
    }

    private func handle(_ events: [FileEventStream.Event]) {
        var affected: Set<String> = []
        for event in events {
            let path = event.path.hasSuffix("/") ? String(event.path.dropLast()) : event.path
            if event.mustRescan {
                for entry in watchIndex where isInside(entry.root, path) || isInside(path, entry.root) {
                    affected.insert(entry.rowID)
                }
                continue
            }
            if isGitNoise(path) { continue }
            affected.formUnion(watchIndex.filter { isInside(path, $0.root) }.map(\.rowID))
        }
        for id in affected { scheduleRefresh(id) }
    }

    private func isGitNoise(_ path: String) -> Bool {
        let noise = ["/objects", "/logs", "/lfs", "/fsmonitor--daemon", "/rr-cache"]
        return watchIndex.contains { entry in noise.contains { isInside(path, entry.root + $0) } }
    }

    // MARK: Fetch and sync

    /// Fetches every remote, then fast-forwards where safe.
    public func sync(_ id: String) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        guard row.snapshot != nil else {
            refresh(id)
            return
        }
        Task {
            await fetchGroup(row.fetchGroup, trigger: .manual)
            await fastForward(id, trigger: .manual)
        }
    }

    public func syncAll() {
        let groups = Dictionary(grouping: rows.filter { $0.snapshot != nil }, by: \.fetchGroup)
        for (group, members) in groups {
            Task {
                await fetchGroup(group, trigger: .manual)
                for member in members { await fastForward(member.id, trigger: .manual) }
            }
        }
    }

    public func commits(in range: String, for id: String) async -> [CommitSummary] {
        guard let services, let snapshot = rows.first(where: { $0.id == id })?.snapshot else { return [] }
        return await services.inspector.commits(in: range, at: snapshot.location)
    }

    /// Public for tests.
    public func runScheduledFetches(now: Date = Date()) {
        guard services != nil, network == .online || network == .unknown, now >= suspendedUntil else { return }
        var multiplier = 1.0
        if isLowPowerMode {
            switch config.settings.lowPower {
            case .pause: return
            case .slowDown: multiplier = 4
            case .ignore: break
            }
        }
        let base = TimeInterval(config.settings.fetchIntervalMinutes * 60) * multiplier
        for (group, members) in Dictionary(grouping: rows, by: \.fetchGroup) {
            guard members.contains(where: { $0.policy != .manual }), !fetchesInFlight.contains(group),
                  !scheduledGroups.contains(group) else { continue }
            let schedule = schedules[group] ?? Schedule()
            guard schedule.authenticationFailures < Self.authenticationFailureLimit else { continue }
            let backoff = pow(2, Double(min(schedule.consecutiveFailures, 5)))
            let jitter = 1 + Double(abs(group.hashValue % 100)) / 1000
            let interval = min(6 * 3600, base * backoff * jitter)
            if let last = schedule.lastAttempt, now.timeIntervalSince(last) < interval { continue }
            scheduledGroups.insert(group)
            let memberIDs = members.map(\.id)
            Task {
                defer { scheduledGroups.remove(group) }
                guard await fetchGroup(group, trigger: .scheduled) else { return }
                for id in memberIDs where rows.first(where: { $0.id == id })?.policy == .autoSync {
                    await fastForward(id, trigger: .scheduled)
                }
            }
        }
    }

    /// Re-reads the repository inside the lane so safety checks see current
    /// config. Returns whether a fetch ran.
    @discardableResult
    private func fetchGroup(_ group: String, trigger: SyncLogEntry.Trigger) async -> Bool {
        guard let services, !fetchesInFlight.contains(group) else { return false }
        let members = rows.filter { $0.fetchGroup == group }
        guard let path = (members.first { $0.workingTree != nil } ?? members.first { $0.snapshot != nil })?.id else {
            members.forEach { refresh($0.id) }
            return false
        }
        fetchesInFlight.insert(group)
        let limiter = fetchLimiter
        let outcome = await inLane(group) { () -> (String, [RemoteFetchResult])? in
            await limiter.run { @MainActor in
                self.setActivity(.fetching, group: group)
                guard case .success(let fresh) = await services.inspector.inspect(URL(fileURLWithPath: path)) else { return nil }
                return (fresh.path, await services.fetcher.fetchAll(fresh))
            }
        }
        fetchesInFlight.remove(group)
        setActivity(.idle, group: group)
        if let (repo, results) = outcome { record(results, group: group, trigger: trigger, repo: repo) }
        for member in rows where member.fetchGroup == group { refresh(member.id) }
        return outcome != nil
    }

    private func fastForward(_ id: String, trigger: SyncLogEntry.Trigger) async {
        guard let services, let row = rows.first(where: { $0.id == id }) else { return }
        let updateDefaultBranch = config.settings.updateDefaultBranch
        let result = await inLane(row.fetchGroup) {
            self.setActivity(.syncing, id: id)
            return await services.sync.run(at: URL(fileURLWithPath: id), updateDefaultBranch: updateDefaultBranch)
        }
        setActivity(.idle, id: id)
        if let index = rows.firstIndex(where: { $0.id == id }), case .success(let sync) = result {
            rows[index].lastSync = sync
            logSync(sync, repo: id, trigger: trigger)
        }
        for member in rows where member.fetchGroup == row.fetchGroup { refresh(member.id) }
    }

    private func inLane<T: Sendable>(_ key: String, _ work: @escaping @MainActor () async -> T) async -> T {
        let previous = lanes[key]
        let task = Task { @MainActor () -> T in
            _ = await previous?.value
            return await work()
        }
        lanes[key] = Task { _ = await task.value }
        return await task.value
    }

    private func setActivity(_ activity: Activity, group: String) {
        for index in rows.indices where rows[index].fetchGroup == group { rows[index].activity = activity }
    }

    private func setActivity(_ activity: Activity, id: String) {
        if let index = rows.firstIndex(where: { $0.id == id }) { rows[index].activity = activity }
    }

    private func record(_ results: [RemoteFetchResult], group: String, trigger: SyncLogEntry.Trigger, repo: String) {
        let now = Date()
        for index in rows.indices where rows[index].fetchGroup == group {
            rows[index].lastFetch = FetchRecord(date: now, results: results)
        }
        var schedule = schedules[group] ?? Schedule()
        schedule.lastAttempt = now
        let failures = results.compactMap { result -> FetchProblem? in
            if case .failed(let problem) = result.outcome { return problem }
            return nil
        }
        schedule.consecutiveFailures = failures.isEmpty ? 0 : schedule.consecutiveFailures + 1
        if failures.contains(where: { $0.kind == .authentication || $0.kind == .hostKeyRejected }) {
            schedule.authenticationFailures = trigger == .manual ? 1 : schedule.authenticationFailures + 1
        } else {
            schedule.authenticationFailures = 0
        }
        schedules[group] = schedule

        var loggedAny = false
        for result in results {
            let entry: (SyncLogEntry.Level, String)?
            switch result.outcome {
            case .fetched(let count) where count > 0: entry = (.info, "\(result.remote): \(count) ref\(count == 1 ? "" : "s") updated")
            case .fetched: entry = nil
            case .fetchedWithWarning(_, let warning): entry = (.warning, "\(result.remote): \(warning.message)")
            case .failed(let problem): entry = (.error, "\(result.remote): \(firstLine(problem.message))")
            }
            if let (level, message) = entry {
                log.append(SyncLogEntry(date: now, repo: repo, action: .fetch, trigger: trigger, level: level, message: message))
                loggedAny = true
            }
        }
        if !loggedAny, trigger == .manual {
            log.append(SyncLogEntry(date: now, repo: repo, action: .fetch, trigger: trigger, level: .info,
                                    message: results.isEmpty ? "No remotes" : "No changes"))
        }
    }

    private func logSync(_ result: SyncResult, repo: String, trigger: SyncLogEntry.Trigger) {
        let now = Date()
        for entry in result.steps {
            let line: (SyncLogEntry.Action, SyncLogEntry.Level, String)?
            switch (entry.step, entry.outcome) {
            case (.fastForward(let branch, _, let ref), .applied):
                line = (.fastForward, .info, "Fast-forwarded \(branch) to \(shortRef(ref))")
            case (.updateBranch(let branch, let ref), .applied):
                line = (.updateBranch, .info, "Moved \(branch) to \(shortRef(ref)) without checking it out")
            case (.fastForward(let branch, _, _), .failed(let message)), (.updateBranch(let branch, _), .failed(let message)):
                line = (.fastForward, .error, "Couldn’t fast-forward \(branch): \(firstLine(message))")
            case (.skip(let branch, let reason), _) where trigger == .manual && reason != .upToDate:
                line = (.skip, .info, "Skipped\(branch.map { " \($0)" } ?? ""): \(reason.explanation)")
            default:
                line = nil
            }
            if let (action, level, message) = line {
                log.append(SyncLogEntry(date: now, repo: repo, action: action, trigger: trigger, level: level, message: message))
            }
        }
    }
}

public func shortRef(_ ref: String) -> String {
    for prefix in ["refs/remotes/", "refs/heads/", "refs/tags/"] where ref.hasPrefix(prefix) {
        return String(ref.dropFirst(prefix.count))
    }
    return ref
}

private func firstLine(_ text: String) -> String {
    text.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? text
}

extension SkipReason {
    public var explanation: String {
        switch self {
        case .bare: "bare repository"
        case .detachedHead: "HEAD is detached"
        case .noRemoteUpstream: "the branch doesn’t track a remote branch"
        case .upstreamGone: "the branch’s upstream is gone"
        case .upToDate: "already up to date"
        case .operationInProgress: "a Git operation is in progress"
        case .uncommittedChanges: "tracked files have uncommitted changes"
        case .localCommits: "the branch has unpushed commits"
        case .checkedOutInAnotherWorktree: "another worktree has the default branch checked out"
        case .headChanged: "HEAD changed or couldn’t be verified"
        }
    }
}

private func isInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
}
