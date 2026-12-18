import Foundation

public enum InspectError: Error, Sendable, Codable {
    case missing(path: String)
    case notARepository(path: String, stderr: String)
    case gitFailed(command: String, termination: Termination, stderr: String)
    case unparseable(command: String)
}

/// Reads a repository's local state. Never touches the network.
public struct RepoInspector: Sendable {
    let git: GitRunner

    public init(git: GitRunner) {
        self.git = git
    }

    public func inspect(_ path: URL) async -> Result<RepoSnapshot, InspectError> {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(.missing(path: path.path))
        }
        let location = RepoLocation.detect(path)
        let located = await git.run(.locate, in: location)
        guard located.succeeded else { return .failure(.notARepository(path: path.path, stderr: located.stderr)) }
        guard let layout = parseLocation(located.stdoutText) else { return .failure(.unparseable(command: "rev-parse")) }

        async let configRun = git.run(.repoConfig, in: location)
        async let worktreesRun = git.run(.worktrees, in: location)
        async let toplevelRun = layout.isBare ? nil : git.run(.showToplevel, in: location)
        async let statusRun = layout.isBare ? nil : git.run(.status, in: location)

        let configOutput = await configRun
        guard configOutput.succeeded || configOutput.termination == .exited(1) else { return .failure(failed(configOutput)) }
        let config = parseRepoConfig(configOutput.stdout)

        var status: StatusReport?
        var root = layout.gitDir
        if let toplevel = await toplevelRun, let statusOutput = await statusRun {
            guard toplevel.succeeded else { return .failure(failed(toplevel)) }
            guard statusOutput.succeeded else { return .failure(failed(statusOutput)) }
            root = toplevel.stdoutText.trimmingCharacters(in: .newlines)
            guard let parsed = parseStatus(statusOutput.stdout) else { return .failure(.unparseable(command: "status")) }
            status = parsed
        }

        let remotes: [RemoteSnapshot]
        switch await compareRemotes(config.remotes, refspecs: config.fetchRefspecs, head: status?.head, in: location) {
        case .success(let value): remotes = value
        case .failure(let error): return .failure(error)
        }

        let worktreesOutput = await worktreesRun
        guard worktreesOutput.succeeded else { return .failure(failed(worktreesOutput)) }

        var submodules: SubmoduleSummary?
        if status != nil, FileManager.default.fileExists(atPath: root + "/.gitmodules") {
            let output = await git.run(.submoduleStatus, in: location)
            submodules = output.succeeded ? parseSubmoduleStatus(output.stdoutText) : nil
        }

        let checkout: Checkout = status.map {
            .workingTree(state: WorkingTreeState(head: $0.head, upstream: $0.upstream, changes: $0.changes,
                                          stashCount: $0.stashCount, operation: operationInProgress(gitDir: layout.gitDir),
                                          submodules: submodules))
        } ?? .bare

        return .success(RepoSnapshot(
            path: root,
            gitDir: layout.gitDir,
            commonDir: layout.commonDir,
            checkout: checkout,
            isShallow: layout.isShallow,
            sshMode: config.sshMode,
            remotes: remotes,
            worktrees: parseWorktrees(worktreesOutput.stdout),
            lastFetchAt: modificationDate(of: URL(fileURLWithPath: layout.commonDir).appendingPathComponent("FETCH_HEAD"))
        ))
    }

    /// Newest first.
    public func commits(in range: String, at location: RepoLocation, limit: Int = 20) async -> [CommitSummary] {
        let output = await git.run(.log(range: range, limit: limit), in: location)
        return output.succeeded ? parseCommits(output.stdoutText) : []
    }

    private func compareRemotes(
        _ configured: [(name: RemoteName, url: String)], refspecs: [RemoteName: [String]],
        head: Head?, in location: RepoLocation
    ) async -> Result<[RemoteSnapshot], InspectError> {
        guard !configured.isEmpty else { return .success([]) }
        let names = configured.map(\.name)
        let headsOutput = await git.run(.remoteHeads(names), in: location)
        guard headsOutput.succeeded else { return .failure(failed(headsOutput)) }
        let defaults = parseRemoteHeads(headsOutput.stdoutText, remotes: names)

        let bases = Array(Set(defaults.values)).sorted()
        var comparisons: [String: [AheadBehind]] = [:]
        var upstreams: [String: String] = [:]
        if !bases.isEmpty {
            var branches = Set(defaults.map { remote, ref in localBranchRef(forRemoteRef: ref, remote: remote) })
            if case .branch(let name, _) = head { branches.insert("refs/heads/\(name)") }
            let output = await git.run(.branchesAgainst(branches: branches.sorted(), bases: bases), in: location)
            guard output.succeeded else { return .failure(failed(output)) }
            for (branch, comparison) in parseBranchComparisons(output.stdoutText, baseCount: bases.count) {
                comparisons[branch] = comparison.counts
                upstreams[branch] = comparison.upstream
            }
            if case .detached = head {
                var counts: [AheadBehind] = []
                for base in bases {
                    let output = await git.run(.countAheadBehind(local: "HEAD", base: base), in: location)
                    guard output.succeeded else { return .failure(failed(output)) }
                    guard let pair = parseAheadBehindPair(output.stdoutText) else {
                        return .failure(.unparseable(command: "rev-list"))
                    }
                    counts.append(pair)
                }
                comparisons["HEAD"] = counts
            }
        }

        let headKey: String? = switch head {
        case .branch(let name, _): "refs/heads/\(name)"
        case .detached: "HEAD"
        case .unborn, nil: nil
        }
        return .success(configured.map { remote in
            guard let ref = defaults[remote.name], let column = bases.firstIndex(of: ref) else {
                return RemoteSnapshot(name: remote.name, url: remote.url, fetchRefspecs: refspecs[remote.name] ?? [],
                                      defaultBranch: .unknown)
            }
            let local = localBranchRef(forRemoteRef: ref, remote: remote.name)
            let localBranch = comparisons[local].map {
                DefaultBranch.LocalBranch(name: String(local.dropFirst("refs/heads/".count)), counts: $0[column],
                                          tracksRemoteDefault: upstreams[local] == ref)
            }
            return RemoteSnapshot(name: remote.name, url: remote.url, fetchRefspecs: refspecs[remote.name] ?? [],
                                  defaultBranch: .known(comparison: .init(
                ref: ref,
                head: headKey.flatMap { comparisons[$0]?[column] },
                localBranch: localBranch
            )))
        })
    }

    private func localBranchRef(forRemoteRef ref: String, remote: RemoteName) -> String {
        let prefix = "refs/remotes/\(remote.rawValue)/"
        return "refs/heads/" + (ref.hasPrefix(prefix) ? ref.dropFirst(prefix.count) : Substring(ref.split(separator: "/").last ?? ""))
    }

    private func failed(_ output: GitOutput) -> InspectError {
        .gitFailed(command: output.command.joined(separator: " "), termination: output.termination, stderr: output.stderr)
    }
}

private func operationInProgress(gitDir: String) -> Operation? {
    let markers: [(String, Operation)] = [
        ("rebase-merge", .rebase), ("rebase-apply", .rebase), ("MERGE_HEAD", .merge),
        ("CHERRY_PICK_HEAD", .cherryPick), ("REVERT_HEAD", .revert), ("BISECT_LOG", .bisect),
    ]
    let directory = URL(fileURLWithPath: gitDir)
    return markers.first { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.0).path) }?.1
}

private func modificationDate(of url: URL) -> Date? {
    try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
}
