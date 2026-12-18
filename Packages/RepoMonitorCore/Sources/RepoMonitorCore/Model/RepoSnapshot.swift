import Foundation

public struct RepoSnapshot: Sendable, Codable {
    public let path: String
    public let gitDir: String
    public let commonDir: String
    public let checkout: Checkout
    public let isShallow: Bool
    public let sshMode: SSHMode
    public let remotes: [RemoteSnapshot]
    public let worktrees: [WorktreeEntry]
    /// Modification time of `FETCH_HEAD`: the last fetch by anyone, not only repo-monitor.
    public let lastFetchAt: Date?

    public var location: RepoLocation {
        let url = URL(fileURLWithPath: path)
        if case .bare = checkout { return .bare(url) }
        return .workTree(url)
    }
}

public enum Checkout: Sendable, Codable {
    case bare
    case workingTree(state: WorkingTreeState)
}

public struct WorkingTreeState: Sendable, Codable {
    public let head: Head
    public let upstream: Upstream
    public let changes: Changes
    public let stashCount: Int
    public let operation: Operation?
    public let submodules: SubmoduleSummary?
}

public struct SubmoduleSummary: Sendable, Codable, Equatable {
    public var total = 0
    public var uninitialized = 0
    /// Checked-out commit differs from the one the superproject records.
    public var outOfDate = 0
    public var conflicted = 0
}

public enum Head: Sendable, Codable, Equatable {
    case branch(name: String, oid: String)
    case unborn(name: String)
    case detached(oid: String)
}

public enum Upstream: Sendable, Codable, Equatable {
    case none
    case tracking(ref: String, counts: AheadBehind)
    /// The branch tracks a ref that no longer exists, usually deleted on the remote.
    case gone(ref: String)
}

public struct AheadBehind: Sendable, Codable, Equatable {
    public let ahead: Int
    public let behind: Int
}

public struct Changes: Sendable, Codable, Equatable {
    public var staged = 0
    public var modified = 0
    public var untracked = 0
    public var conflicted = 0
    /// Submodules whose checked-out commit, tracked content, or untracked content differ.
    public var submodules = 0

    public var hasTrackedChanges: Bool { staged + modified + conflicted + submodules > 0 }
}

public enum Operation: String, Sendable, Codable {
    case merge, rebase, cherryPick, revert, bisect
}

public struct RemoteSnapshot: Sendable, Codable {
    public let name: RemoteName
    public let url: String
    public let fetchRefspecs: [String]
    public let defaultBranch: DefaultBranch

    /// Refspecs whose destination is outside remote-tracking refs, such as
    /// `+refs/heads/*:refs/heads/*` or `refs/tags/*:refs/tags/*`. With `--prune`
    /// or `+`, fetching them can delete or move local branches, tags or notes.
    public var refspecsWritingLocalRefs: [String] {
        fetchRefspecs.filter { refspec in
            guard !refspec.hasPrefix("^"), let colon = refspec.firstIndex(of: ":") else { return false }
            let destination = refspec[refspec.index(after: colon)...]
            return !destination.isEmpty && !destination.hasPrefix("refs/remotes/")
        }
    }
}

public enum DefaultBranch: Sendable, Codable {
    /// Git 2.48+ creates `refs/remotes/<remote>/HEAD` on fetch.
    case unknown
    case known(comparison: Comparison)

    public struct Comparison: Sendable, Codable {
        /// Remote-tracking ref, such as `refs/remotes/origin/main`.
        public let ref: String
        /// HEAD against the remote default; absent for bare repos and unborn branches.
        public let head: AheadBehind?
        /// The local branch of the same name, when it exists.
        public let localBranch: LocalBranch?
    }

    public struct LocalBranch: Sendable, Codable, Equatable {
        public let name: String
        public let counts: AheadBehind
        /// The local branch's upstream is this remote default, e.g. `main` tracks `origin/main`.
        public let tracksRemoteDefault: Bool
    }
}

public struct WorktreeEntry: Sendable, Codable {
    public let path: String
    public let head: WorktreeHead
    public let isLocked: Bool
    public let isPrunable: Bool
}

public struct CommitSummary: Sendable, Codable, Identifiable, Equatable {
    public let hash: String
    public let author: String
    public let date: Date
    public let subject: String
    public var id: String { hash }
}

public enum WorktreeHead: Sendable, Codable, Equatable {
    case bare
    case branch(String)
    case detached
}
