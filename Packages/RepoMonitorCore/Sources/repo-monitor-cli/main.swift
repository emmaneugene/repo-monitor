import RepoMonitorCore
import Foundation

let usage = """
    usage: repo-monitor-cli status [--jobs N] <path>...
           repo-monitor-cli fetch  [--jobs N] <path>...
           repo-monitor-cli sync   [--no-update-default-branch] <path>...
           repo-monitor-cli monitor --support-dir DIR [--seconds N] [--scheduled-pass]

    Prints JSON to stdout.
      status  local status of each repository
      fetch   fetches every remote, then reports status
      sync    fast-forwards where safe (no fetch), then reports status
      monitor runs the app's engine on DIR/config.json for N seconds (default 10),
              optionally running one scheduled fetch pass once status is loaded,
              then prints every row and the sync log
    """

struct Report: Encodable {
    let input: String
    let fetch: [RemoteFetchResult]?
    let sync: SyncResult?
    let snapshot: RepoSnapshot?
    let error: InspectError?
}

struct Output: Encodable {
    let git: GitEnvironment
    let repos: [Report]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func takeOption(_ name: String, from arguments: inout [String]) -> String? {
    guard let flag = arguments.firstIndex(of: name) else { return nil }
    guard flag + 1 < arguments.count else { fail(usage) }
    let value = arguments[flag + 1]
    arguments.removeSubrange(flag...(flag + 1))
    return value
}

func takeFlag(_ name: String, from arguments: inout [String]) -> Bool {
    guard let flag = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: flag)
    return true
}

func emit<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(value) else { fail("repo-monitor-cli: could not encode output") }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { fail(usage) }
arguments.removeFirst()

if command == "monitor" {
    guard let directory = takeOption("--support-dir", from: &arguments) else { fail(usage) }
    let seconds = takeOption("--seconds", from: &arguments).map { Int($0) ?? -1 } ?? 10
    guard seconds >= 0 else { fail(usage) }
    let scheduledPass = takeFlag("--scheduled-pass", from: &arguments)
    await runMonitor(directory: URL(fileURLWithPath: directory), seconds: seconds, scheduledPass: scheduledPass)
    exit(0)
}

guard ["status", "fetch", "sync"].contains(command) else { fail(usage) }
let jobs = takeOption("--jobs", from: &arguments).map { Int($0) ?? 0 } ?? 4
guard jobs > 0 else { fail(usage) }
let updateDefaultBranch = !takeFlag("--no-update-default-branch", from: &arguments)
guard !arguments.isEmpty else { fail(usage) }
let inputs = arguments

let environment: GitEnvironment
switch await GitEnvironment.resolve() {
case .success(let value): environment = value
case .failure(let error): fail("repo-monitor-cli: \(error)")
}
let git = GitRunner(environment: environment)
let inspector = RepoInspector(git: git)
let fetcher = Fetcher(git: git)
let safeSync = SafeSync(git: git)

let reports = await boundedMap(inputs, limit: jobs) { input -> Report in
    let url = URL(fileURLWithPath: input).standardizedFileURL
    var fetched: [RemoteFetchResult]?
    var synced: SyncResult?
    if command == "fetch", case .success(let before) = await inspector.inspect(url) {
        fetched = await fetcher.fetchAll(before)
    }
    if command == "sync", case .success(let result) = await safeSync.run(at: url, updateDefaultBranch: updateDefaultBranch) {
        synced = result
    }
    switch await inspector.inspect(url) {
    case .success(let snapshot): return Report(input: input, fetch: fetched, sync: synced, snapshot: snapshot, error: nil)
    case .failure(let error): return Report(input: input, fetch: fetched, sync: synced, snapshot: nil, error: error)
    }
}
emit(Output(git: environment, repos: reports))

struct MonitorRow: Encodable {
    let path: String
    let policy: SyncPolicy
    let tags: [String]
    let branch: String?
    let behind: Int
    let dirty: Bool
    let error: Bool
    let untracked: Int?
    let fetched: Bool
    let sync: [SyncStep]?
}

struct MonitorOutput: Encodable {
    let rows: [MonitorRow]
    let log: [SyncLogEntry]
}

@MainActor
func runMonitor(directory: URL, seconds: Int, scheduledPass: Bool) async {
    let monitor = Monitor(directory: directory)
    await monitor.start()
    if let problem = monitor.configProblem { fail("repo-monitor-cli: \(problem)") }
    let deadline = ContinuousClock.now + .seconds(5)
    while monitor.rows.contains(where: { if case .loading = $0.inspection { true } else { false } }),
          ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(100))
    }
    if scheduledPass { monitor.runScheduledFetches() }
    try? await Task.sleep(for: .seconds(seconds))
    emit(MonitorOutput(
        rows: monitor.rows.map { row in
            var branch: String?
            if case .branch(let name, _)? = row.workingTree?.head { branch = name }
            return MonitorRow(path: row.path, policy: row.policy, tags: row.tags, branch: branch,
                              behind: row.behindCount, dirty: row.isDirty, error: row.hasError,
                              untracked: row.workingTree?.changes.untracked, fetched: row.lastFetch != nil,
                              sync: row.lastSync?.steps.map(\.step))
        },
        log: monitor.log.entries
    ))
}
