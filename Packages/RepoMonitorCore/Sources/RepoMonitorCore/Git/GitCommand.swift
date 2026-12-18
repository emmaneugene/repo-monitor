import Foundation

public struct RemoteName: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    init(_ rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    public var description: String { rawValue }
}

/// A user's `core.sshCommand` or `GIT_SSH_COMMAND` takes precedence.
public enum SSHMode: String, Sendable, Codable {
    case userConfigured
    case batchDefault
}

/// The closed set of git invocations repo-monitor makes. There is deliberately no
/// raw-argument case. Only three cases write to a repository:
/// - `fetch` updates remote-tracking refs and tags, never the working tree.
///   `pruneTags` is forced off: with it, a fetch deletes local tags the remote
///   lacks, including unpushed ones and other remotes' tags.
/// - `fastForward` is `merge --ff-only --no-autostash --no-overwrite-ignore`
///   with the branch's `mergeOptions` cleared (they could request `--squash`)
///   and submodule recursion off: it moves the checked-out branch forward or
///   fails without changing anything, ignored files included. Hooks still run,
///   since git-lfs needs its post-merge hook.
/// - `updateBranch` fetches from the repository itself, which refuses
///   non-fast-forward updates and branches checked out in any worktree.
enum GitCommand: Sendable {
    case locate
    case showToplevel
    case status
    case repoConfig
    case remoteHeads([RemoteName])
    case branchesAgainst(branches: [String], bases: [String])
    case countAheadBehind(local: String, base: String)
    case worktrees
    case fetch(RemoteName, SSHMode)
    case headState
    case fastForward(branch: String, toRef: String, SSHMode)
    case updateBranch(String, toRef: String)
    case submoduleStatus
    case log(range: String, limit: Int)

    var arguments: [String] {
        switch self {
        case .locate:
            ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir",
             "--is-bare-repository", "--is-shallow-repository"]
        case .showToplevel:
            ["rev-parse", "--path-format=absolute", "--show-toplevel"]
        case .status:
            ["status", "--porcelain=v2", "--branch", "--show-stash", "-z"]
        case .repoConfig:
            ["config", "-z", "--get-regexp", #"^(remote\..+\.(url|fetch)|core\.sshcommand)$"#]
        case .remoteHeads(let remotes):
            ["for-each-ref", "--format=%(refname)%00%(symref)", "--end-of-options"]
                + remotes.map { "refs/remotes/\($0.rawValue)/HEAD" }
        case .branchesAgainst(let branches, let bases):
            ["for-each-ref",
             "--format=" + (["%(refname)", "%(upstream)"] + bases.map { "%(ahead-behind:\($0))" }).joined(separator: "%00"),
             "--end-of-options"] + branches
        case .countAheadBehind(let local, let base):
            ["rev-list", "--left-right", "--count", "\(local)...\(base)", "--"]
        case .worktrees:
            ["worktree", "list", "--porcelain", "-z"]
        case .fetch(let remote, _):
            ["-c", "credential.interactive=never",
             "-c", "fetch.pruneTags=false", "-c", "remote.\(remote.rawValue).pruneTags=false",
             "fetch", "--prune", "--tags", "--porcelain", "--end-of-options", remote.rawValue]
        case .headState:
            ["rev-parse", "HEAD", "--symbolic-full-name", "HEAD"]
        case .fastForward(let branch, let ref, _):
            ["-c", "credential.interactive=never", "-c", "submodule.recurse=false",
             "-c", "branch.\(branch).mergeOptions=",
             "merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", "--no-edit", "--end-of-options", ref]
        case .updateBranch(let branch, let ref):
            ["fetch", "--no-write-fetch-head", "--no-tags", ".", "--end-of-options", "\(ref):refs/heads/\(branch)"]
        case .submoduleStatus:
            ["submodule", "status"]
        case .log(let range, let limit):
            ["log", "--format=%h%x1f%an%x1f%ct%x1f%s", "-n", String(limit), "--end-of-options", range, "--"]
        }
    }

    var timeout: Duration {
        switch self {
        case .fetch: .seconds(120)
        case .fastForward, .submoduleStatus: .seconds(60)
        default: .seconds(15)
        }
    }

    var sshMode: SSHMode? {
        switch self {
        case .fetch(_, let mode), .fastForward(_, _, let mode): mode
        default: nil
        }
    }
}
