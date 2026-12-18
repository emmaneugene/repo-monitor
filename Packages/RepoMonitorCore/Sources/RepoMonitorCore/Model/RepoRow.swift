import Foundation

public enum Inspection: Sendable {
    case loading
    case loaded(RepoSnapshot)
    case failed(InspectError)
}

public enum Activity: Sendable, Equatable {
    case idle
    case fetching
    case syncing
}

public struct FetchRecord: Sendable {
    public let date: Date
    public let results: [RemoteFetchResult]
}

public struct RepoRow: Identifiable, Sendable {
    /// The absolute path.
    public let id: String
    public var policy: SyncPolicy
    public var tags: [String]
    public var inspection: Inspection = .loading
    public var activity: Activity = .idle
    public var lastFetch: FetchRecord?
    public var lastSync: SyncResult?

    public var path: String { id }

    public var name: String {
        let last = URL(fileURLWithPath: id).lastPathComponent
        return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
    }

    public var snapshot: RepoSnapshot? {
        if case .loaded(let snapshot) = inspection { return snapshot }
        return nil
    }

    public var inspectError: InspectError? {
        if case .failed(let error) = inspection { return error }
        return nil
    }

    public var workingTree: WorkingTreeState? {
        if case .workingTree(let state)? = snapshot?.checkout { return state }
        return nil
    }

    /// Repositories sharing a common dir share refs, so they are fetched once.
    public var fetchGroup: String { snapshot?.commonDir ?? id }

    public var isDirty: Bool {
        guard let state = workingTree else { return false }
        return state.changes.hasTrackedChanges || state.changes.untracked > 0 || state.operation != nil
    }

    /// Behind the branch's upstream, or the local default branch is behind the remote default it tracks.
    public var behindCount: Int {
        var behind = 0
        if case .tracking(_, let counts)? = workingTree?.upstream { behind = counts.behind }
        for remote in snapshot?.remotes ?? [] {
            if case .known(let comparison) = remote.defaultBranch,
               let local = comparison.localBranch, local.tracksRemoteDefault {
                behind = max(behind, local.counts.behind)
            }
        }
        return behind
    }

    public var isBehind: Bool { behindCount > 0 }

    public var failedFetches: [RemoteFetchResult] {
        (lastFetch?.results ?? []).filter { if case .failed = $0.outcome { true } else { false } }
    }

    public var hasError: Bool { inspectError != nil || !failedFetches.isEmpty }

    public var hasWarning: Bool {
        let fetchWarning = (lastFetch?.results ?? []).contains { if case .fetchedWithWarning = $0.outcome { true } else { false } }
        if lastSync?.steps.contains(where: { if case .failed = $0.outcome { true } else { false } }) == true { return true }
        return fetchWarning
    }

    public var hasConflict: Bool {
        guard let state = workingTree else { return false }
        return state.changes.conflicted > 0 || state.operation != nil
    }

    public var upstreamGone: Bool {
        if case .gone? = workingTree?.upstream { return true }
        return false
    }

    public var needsAttention: Bool { hasError || isBehind || hasConflict || upstreamGone }

    public var lastFetchAt: Date? { snapshot?.lastFetchAt }
}
