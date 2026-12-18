import Foundation

public enum SyncStep: Sendable, Codable, Equatable {
    /// Fast-forward the checked-out branch, currently at `fromOid`, with `merge --ff-only`.
    case fastForward(branch: String, fromOid: String, toRef: String)
    /// Move the local default branch, which is not checked out here.
    case updateBranch(branch: String, toRef: String)
    case skip(branch: String?, reason: SkipReason)
}

public enum SkipReason: String, Sendable, Codable {
    case bare
    case detachedHead
    case noRemoteUpstream
    case upstreamGone
    case upToDate
    case operationInProgress
    case uncommittedChanges
    case localCommits
    case checkedOutInAnotherWorktree
    /// HEAD moved between planning and running.
    case headChanged
}

public struct SyncResult: Sendable, Codable {
    public let steps: [StepResult]

    public struct StepResult: Sendable, Codable {
        public let step: SyncStep
        public let outcome: Outcome
    }

    public enum Outcome: Sendable, Codable, Equatable {
        case applied
        case skipped
        case failed(message: String)
    }
}

/// The only changes repo-monitor makes to local branches.
///
/// The checked-out branch is fast-forwarded to its remote upstream when it has
/// no local commits, no tracked changes and nothing in progress. Untracked
/// files are allowed because git refuses a merge that would overwrite one.
/// With `updateDefaultBranch`, a default branch that is not checked out also
/// moves forward without touching any working tree.
public func planSync(_ snapshot: RepoSnapshot, updateDefaultBranch: Bool) -> [SyncStep] {
    guard case .workingTree(let state) = snapshot.checkout else { return [.skip(branch: nil, reason: .bare)] }
    var steps: [SyncStep] = []
    var current: String?

    switch state.head {
    case .detached:
        steps.append(.skip(branch: nil, reason: .detachedHead))
    case .unborn(let name):
        steps.append(.skip(branch: name, reason: .noRemoteUpstream))
    case .branch(let name, let oid):
        current = name
        steps.append(planCheckedOut(name, oid: oid, state: state, remotes: snapshot.remotes))
    }

    guard updateDefaultBranch, let (ref, local) = trackedDefaultBranch(snapshot.remotes), local.name != current,
          local.counts.behind > 0 else { return steps }
    if local.counts.ahead > 0 {
        steps.append(.skip(branch: local.name, reason: .localCommits))
    } else if snapshot.worktrees.contains(where: { $0.head == .branch(local.name) }) {
        steps.append(.skip(branch: local.name, reason: .checkedOutInAnotherWorktree))
    } else {
        steps.append(.updateBranch(branch: local.name, toRef: ref))
    }
    return steps
}

private func planCheckedOut(_ name: String, oid: String, state: WorkingTreeState, remotes: [RemoteSnapshot]) -> SyncStep {
    let upstream: String
    let counts: AheadBehind
    switch state.upstream {
    case .none: return .skip(branch: name, reason: .noRemoteUpstream)
    case .gone: return .skip(branch: name, reason: .upstreamGone)
    case .tracking(let short, let value):
        guard let ref = remoteTrackingRef(short, remotes: remotes) else { return .skip(branch: name, reason: .noRemoteUpstream) }
        upstream = ref
        counts = value
    }
    guard counts.behind > 0 else { return .skip(branch: name, reason: .upToDate) }
    guard counts.ahead == 0 else { return .skip(branch: name, reason: .localCommits) }
    guard state.operation == nil else { return .skip(branch: name, reason: .operationInProgress) }
    guard !state.changes.hasTrackedChanges else { return .skip(branch: name, reason: .uncommittedChanges) }
    return .fastForward(branch: name, fromOid: oid, toRef: upstream)
}

/// `origin/feature` → `refs/remotes/origin/feature`. Remote names may contain
/// slashes, so the longest matching remote wins. A local upstream has no remote.
private func remoteTrackingRef(_ short: String, remotes: [RemoteSnapshot]) -> String? {
    remotes.map(\.name.rawValue)
        .filter { short.hasPrefix($0 + "/") }
        .max { $0.count < $1.count }
        .map { _ in "refs/remotes/" + short }
}

private func trackedDefaultBranch(_ remotes: [RemoteSnapshot]) -> (String, DefaultBranch.LocalBranch)? {
    remotes.lazy.compactMap { remote -> (String, DefaultBranch.LocalBranch)? in
        guard case .known(let comparison) = remote.defaultBranch,
              let local = comparison.localBranch, local.tracksRemoteDefault else { return nil }
        return (comparison.ref, local)
    }.first
}

/// Re-checks HEAD immediately before merging, because `merge` acts on
/// whatever is checked out at that moment.
public struct SafeSync: Sendable {
    let git: GitRunner
    let inspector: RepoInspector

    public init(git: GitRunner) {
        self.git = git
        self.inspector = RepoInspector(git: git)
    }

    public func run(at path: URL, updateDefaultBranch: Bool) async -> Result<SyncResult, InspectError> {
        let snapshot: RepoSnapshot
        switch await inspector.inspect(path) {
        case .success(let value): snapshot = value
        case .failure(let error): return .failure(error)
        }
        var results: [SyncResult.StepResult] = []
        for step in planSync(snapshot, updateDefaultBranch: updateDefaultBranch) {
            results.append(await apply(step, snapshot: snapshot))
        }
        return .success(SyncResult(steps: results))
    }

    private func apply(_ step: SyncStep, snapshot: RepoSnapshot) async -> SyncResult.StepResult {
        let command: GitCommand
        switch step {
        case .skip:
            return .init(step: step, outcome: .skipped)
        case .fastForward(let branch, let oid, let ref):
            let head = await git.run(.headState, in: snapshot.location)
            guard head.succeeded, head.stdoutText.split(separator: "\n").map(String.init) == [oid, "refs/heads/\(branch)"] else {
                return .init(step: .skip(branch: branch, reason: .headChanged), outcome: .skipped)
            }
            command = .fastForward(branch: branch, toRef: ref, snapshot.sshMode)
        case .updateBranch(let branch, let ref):
            command = .updateBranch(branch, toRef: ref)
        }
        let output = await git.run(command, in: snapshot.location)
        return .init(step: step, outcome: output.succeeded
            ? .applied
            : .failed(message: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
}
