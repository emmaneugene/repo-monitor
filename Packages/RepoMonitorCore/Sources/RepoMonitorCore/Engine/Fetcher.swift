import Foundation

public struct RemoteFetchResult: Sendable, Codable {
    public let remote: RemoteName
    public let outcome: FetchOutcome
    public let durationMilliseconds: Int
}

public enum FetchOutcome: Sendable, Codable {
    case fetched(refsUpdated: Int)
    /// Refs were updated but git still exited non-zero, e.g. a local tag differs from the remote's.
    case fetchedWithWarning(refsUpdated: Int, warning: FetchProblem)
    case failed(problem: FetchProblem)
}

public struct FetchProblem: Sendable, Codable {
    public enum Kind: String, Sendable, Codable {
        case authentication
        case hostKeyRejected
        case repositoryNotFound
        case unreachable
        case timedOut
        /// A fetch refspec writes outside `refs/remotes/`.
        case unsafeRefspec
        case locked
        case tagConflict
        case other
    }

    public let kind: Kind
    public let message: String
}

/// Fetches each remote separately so every error belongs to one remote.
/// Refspecs writing local refs are allowed only in bare repos without worktrees.
public struct Fetcher: Sendable {
    let git: GitRunner

    public init(git: GitRunner) {
        self.git = git
    }

    public func fetchAll(_ snapshot: RepoSnapshot) async -> [RemoteFetchResult] {
        var results: [RemoteFetchResult] = []
        let isBareMirror = if case .bare = snapshot.checkout { snapshot.worktrees.allSatisfy { $0.head == .bare } } else { false }
        for remote in snapshot.remotes {
            let unsafe = remote.refspecsWritingLocalRefs
            if !isBareMirror, !unsafe.isEmpty {
                let message = "Skipped: refspec \(unsafe.joined(separator: ", ")) could change local refs."
                results.append(RemoteFetchResult(remote: remote.name,
                                                 outcome: .failed(problem: FetchProblem(kind: .unsafeRefspec, message: message)),
                                                 durationMilliseconds: 0))
                continue
            }
            let started = ContinuousClock.now
            let output = await git.run(.fetch(remote.name, snapshot.sshMode), in: snapshot.location)
            let elapsed = ContinuousClock.now - started
            results.append(RemoteFetchResult(
                remote: remote.name,
                outcome: classifyFetch(output),
                durationMilliseconds: Int(elapsed.timeInterval * 1000)
            ))
        }
        return results
    }
}

/// `--porcelain` prints one `<flag> <old> <new> <ref>` line per changed ref on
/// stdout; `!` marks a rejected ref. Remote-tracking refspecs force-update,
/// so a rejection there is a tag that differs locally.
func classifyFetch(_ output: GitOutput) -> FetchOutcome {
    let lines = output.stdoutText.split(separator: "\n")
    let rejected = lines.filter { $0.hasPrefix("!") }.map { $0.split(separator: " ").last.map(String.init) ?? "" }
    let updated = lines.count - rejected.count
    if output.succeeded { return .fetched(refsUpdated: updated) }
    if output.termination == .timedOut {
        return .failed(problem: FetchProblem(kind: .timedOut, message: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    if !rejected.isEmpty, rejected.allSatisfy({ $0.hasPrefix("refs/tags/") }), classifyStderr(output.stderr).kind != .locked {
        let message = "Conflicting tags: " + rejected.map { String($0.dropFirst("refs/tags/".count)) }.joined(separator: ", ")
        return .fetchedWithWarning(refsUpdated: updated, warning: FetchProblem(kind: .tagConflict, message: message))
    }
    let stderr = output.stderr.isEmpty && !rejected.isEmpty ? "Rejected: " + rejected.joined(separator: ", ") : output.stderr
    return .failed(problem: classifyStderr(stderr))
}

/// Relies on `LC_ALL=C`, which `GitRunner` sets, so messages are untranslated.
func classifyStderr(_ stderr: String) -> FetchProblem {
    let rules: [(FetchProblem.Kind, [String])] = [
        (.hostKeyRejected, ["Host key verification failed"]),
        (.authentication, ["Authentication failed", "Permission denied (publickey", "could not read Username",
                           "could not read Password", "terminal prompts disabled", "unable to get password", "returned error: 401",
                           "returned error: 403", "Access denied"]),
        (.repositoryNotFound, ["Repository not found", "does not appear to be a git repository",
                               "returned error: 404"]),
        (.unreachable, ["Could not resolve host", "Connection refused", "Connection timed out",
                        "Operation timed out", "Network is unreachable", "No route to host", "Failed to connect to"]),
        (.locked, [".lock': File exists", "Unable to create"]),
    ]
    let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    let kind = rules.first { _, needles in needles.contains { message.localizedCaseInsensitiveContains($0) } }?.0 ?? .other
    return FetchProblem(kind: kind, message: message)
}
