import RepoMonitorCore
import SwiftUI

extension RepoRow {
    var branchLabel: String {
        if inspectError != nil { return "—" }
        guard let snapshot else { return "…" }
        guard case .workingTree(let state) = snapshot.checkout else { return "bare" }
        switch state.head {
        case .branch(let name, _): return name
        case .unborn(let name): return "\(name) (no commits)"
        case .detached(let oid): return "@" + oid.prefix(7)
        }
    }

    var upstreamLabel: String {
        switch workingTree?.upstream {
        case .tracking(let ref, let counts)?: return "\(ref) \(aheadBehindLabel(counts) ?? "✓")"
        case .gone(let ref)?: return "\(ref) gone"
        case .none?, nil: return snapshot == nil ? "" : "—"
        }
    }

    var workingTreeLabel: String {
        guard workingTree != nil else { return "" }
        return isDirty ? "dirty" : "clean"
    }

    var changesLabel: String {
        guard let state = workingTree else { return "" }
        let c = state.changes
        var parts: [String] = []
        if c.conflicted > 0 { parts.append("⚠\(c.conflicted)") }
        if c.staged > 0 { parts.append("●\(c.staged)") }
        if c.modified > 0 { parts.append("✚\(c.modified)") }
        if c.untracked > 0 { parts.append("?\(c.untracked)") }
        if c.submodules > 0 { parts.append("◫\(c.submodules)") }
        if state.stashCount > 0 { parts.append("≡\(state.stashCount)") }
        if let operation = state.operation { parts.insert(operation.label, at: 0) }
        return parts.isEmpty ? "clean" : parts.joined(separator: " ")
    }

    var remotesLabel: String {
        guard let snapshot else { return "" }
        if snapshot.remotes.isEmpty { return "no remotes" }
        return snapshot.remotes.map { remote in
            let failed = failedFetches.contains { $0.remote == remote.name }
            let status: String
            switch remote.defaultBranch {
            case .unknown: status = "?"
            case .known(let comparison): status = comparison.head.map { aheadBehindLabel($0) ?? "✓" } ?? "—"
            }
            return "\(remote.name) \(failed ? "✕" : status)"
        }.joined(separator: "  ")
    }

    /// One line per remote: how HEAD compares with its default branch, and any fetch failure.
    var remotesHelp: String {
        guard let snapshot else { return "" }
        if snapshot.remotes.isEmpty { return "No remotes" }
        return snapshot.remotes.map { remote in
            var line: String
            switch remote.defaultBranch {
            case .unknown:
                line = "\(remote.name): default branch unknown"
            case .known(let comparison):
                let branch = shortRef(comparison.ref)
                line = comparison.head.map { "HEAD is \(aheadBehindPhrase($0)) \(branch)" } ?? "\(branch): nothing to compare"
            }
            if let failure = failedFetches.first(where: { $0.remote == remote.name }), case .failed(let problem) = failure.outcome {
                line += " · last fetch failed: \(problem.kind.label)"
            }
            return line
        }.joined(separator: "\n")
    }

    var statusColor: Color {
        if hasError { return .red }
        if hasConflict || upstreamGone || hasWarning { return .orange }
        if isBehind { return .blue }
        if isDirty { return .yellow }
        return .green.opacity(0.7)
    }

    var attentionReason: String {
        if let error = inspectError { return error.summary }
        if let failure = failedFetches.first, case .failed(let problem) = failure.outcome {
            return "\(failure.remote): \(problem.kind.label)"
        }
        if hasConflict { return workingTree?.operation.map { "\($0.label) in progress" } ?? "Conflicts" }
        if upstreamGone { return "Upstream gone" }
        if isBehind { return behindCount == 1 ? "1 commit behind" : "\(behindCount) commits behind" }
        if isDirty { return changesLabel }
        return "Up to date"
    }

    var lastFetchSortKey: Date { lastFetchAt ?? .distantPast }
}

func aheadBehindPhrase(_ counts: AheadBehind) -> String {
    switch (counts.ahead, counts.behind) {
    case (0, 0): "even with"
    case (let ahead, 0): "\(ahead) ahead of"
    case (0, let behind): "\(behind) behind"
    case (let ahead, let behind): "\(ahead) ahead, \(behind) behind"
    }
}

func aheadBehindLabel(_ counts: AheadBehind) -> String? {
    var parts: [String] = []
    if counts.ahead > 0 { parts.append("↑\(counts.ahead)") }
    if counts.behind > 0 { parts.append("↓\(counts.behind)") }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
}

extension RepoMonitorCore.Operation {
    var label: String {
        switch self {
        case .merge: "Merge"
        case .rebase: "Rebase"
        case .cherryPick: "Cherry-pick"
        case .revert: "Revert"
        case .bisect: "Bisect"
        }
    }
}

extension FetchProblem.Kind {
    var label: String {
        switch self {
        case .authentication: "authentication failed"
        case .hostKeyRejected: "host key rejected"
        case .repositoryNotFound: "repository not found"
        case .unreachable: "remote unreachable"
        case .timedOut: "timed out"
        case .unsafeRefspec: "refspec could change local refs"
        case .locked: "lock error"
        case .tagConflict: "tag conflict"
        case .other: "fetch failed"
        }
    }
}

extension InspectError {
    var summary: String {
        switch self {
        case .missing: "Folder not found"
        case .notARepository: "Not a Git repository"
        case .gitFailed(let command, _, let stderr):
            stderr.split(separator: "\n").first.map(String.init) ?? "git \(command) failed"
        case .unparseable(let command): "Unexpected output from git \(command)"
        }
    }
}

extension GitEnvironmentError {
    var summary: String {
        switch self {
        case .gitNotFound: "Git not found on PATH."
        case .versionUnreadable(let path, let output): "Couldn’t read the Git version at \(path). \(output)"
        case .gitTooOld(let path, let found, let required): "Git \(required) or later required. Found \(found) at \(path)."
        }
    }
}

extension SyncPolicy {
    var label: String {
        switch self {
        case .manual: "Manual"
        case .autoFetch: "Auto-Fetch"
        case .autoSync: "Auto-Sync"
        }
    }

    var symbol: String {
        switch self {
        case .manual: "hand.raised"
        case .autoFetch: "arrow.down.circle"
        case .autoSync: "arrow.triangle.2.circlepath"
        }
    }

    var help: String {
        switch self {
        case .manual: "Sync only when you ask."
        case .autoFetch: "Fetch all remotes on schedule. Local branches stay as they are."
        case .autoSync: "Sync on schedule."
        }
    }
}

func fetchedAgo(_ date: Date?) -> String {
    switch relativeAge(date) {
    case "never": "never"
    case "now": "just now"
    case let age: "\(age) ago"
    }
}

func relativeAge(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "never" }
    let seconds = max(0, now.timeIntervalSince(date))
    switch seconds {
    case ..<60: return "now"
    case ..<3600: return "\(Int(seconds / 60))m"
    case ..<86400: return "\(Int(seconds / 3600))h"
    default: return "\(Int(seconds / 86400))d"
    }
}
