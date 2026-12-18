import Foundation

struct Location {
    let gitDir: String
    let commonDir: String
    let isBare: Bool
    let isShallow: Bool
}

func parseLocation(_ text: String) -> Location? {
    let lines = text.split(separator: "\n").map(String.init)
    guard lines.count == 4 else { return nil }
    return Location(gitDir: lines[0], commonDir: lines[1], isBare: lines[2] == "true", isShallow: lines[3] == "true")
}

struct StatusReport {
    var head: Head = .detached(oid: "")
    var upstream: Upstream = .none
    var changes = Changes()
    var stashCount = 0
}

/// Parses `git status --porcelain=v2 --branch --show-stash -z`.
func parseStatus(_ data: Data) -> StatusReport? {
    var report = StatusReport()
    var oid: String?
    var branch: String?
    var upstreamRef: String?
    var counts: AheadBehind?

    let records = String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: true)
    var index = records.startIndex
    while index < records.endIndex {
        let record = records[index]
        index += 1
        if record.hasPrefix("# ") {
            let parts = record.dropFirst(2).split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = String(parts[1])
            switch parts[0] {
            case "branch.oid": oid = value
            case "branch.head": branch = value
            case "branch.upstream": upstreamRef = value
            case "branch.ab":
                let numbers = value.split(separator: " ").compactMap { Int($0.dropFirst()) }
                guard numbers.count == 2 else { return nil }
                counts = AheadBehind(ahead: numbers[0], behind: numbers[1])
            case "stash": report.stashCount = Int(value) ?? 0
            default: break
            }
            continue
        }
        let fields = record.split(separator: " ", maxSplits: 3)
        switch fields.first {
        case "1", "2":
            guard fields.count >= 3 else { return nil }
            let xy = Array(fields[1])
            guard xy.count == 2 else { return nil }
            if xy[0] != "." { report.changes.staged += 1 }
            if xy[1] != "." { report.changes.modified += 1 }
            if isChangedSubmodule(fields[2]) { report.changes.submodules += 1 }
            if fields[0] == "2" { index += 1 }
        case "u":
            report.changes.conflicted += 1
        case "?":
            report.changes.untracked += 1
        default:
            continue
        }
    }

    guard let oid, let branch else { return nil }
    switch (branch, oid) {
    case ("(detached)", _): report.head = .detached(oid: oid)
    case (_, "(initial)"): report.head = .unborn(name: branch)
    default: report.head = .branch(name: branch, oid: oid)
    }
    switch (upstreamRef, counts) {
    case (nil, _): report.upstream = .none
    case (let ref?, nil): report.upstream = .gone(ref: ref)
    case (let ref?, let counts?): report.upstream = .tracking(ref: ref, counts: counts)
    }
    return report
}

/// `N...` for a regular path; `S<c><m><u>` for a submodule, `.` meaning unchanged.
private func isChangedSubmodule(_ field: Substring) -> Bool {
    field.first == "S" && field.dropFirst().contains { $0 != "." }
}

struct RepoConfig {
    var remotes: [(name: RemoteName, url: String)] = []
    var fetchRefspecs: [RemoteName: [String]] = [:]
    var sshMode: SSHMode = .batchDefault
}

/// Parses `git config -z --get-regexp ...`: records of `key\nvalue\0`.
/// Remote names may contain dots, so the name is everything between
/// `remote.` and the final `.url`.
func parseRepoConfig(_ data: Data) -> RepoConfig {
    var config = RepoConfig()
    for record in String(decoding: data, as: UTF8.self).split(separator: "\0") {
        let parts = record.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let key = parts[0]
        let value = parts.count > 1 ? String(parts[1]) : ""
        if key.lowercased() == "core.sshcommand" {
            config.sshMode = .userConfigured
        } else if key.hasPrefix("remote."), key.hasSuffix(".fetch") {
            let name = RemoteName(String(key.dropFirst("remote.".count).dropLast(".fetch".count)))
            if value.isEmpty {
                config.fetchRefspecs[name] = []
            } else {
                config.fetchRefspecs[name, default: []].append(value)
            }
        } else if key.hasPrefix("remote."), key.hasSuffix(".url") {
            let name = RemoteName(String(key.dropFirst("remote.".count).dropLast(".url".count)))
            if !config.remotes.contains(where: { $0.name == name }) {
                config.remotes.append((name, value))
            }
        }
    }
    return config
}

/// Parses `%(refname)%00%(symref)` lines into remote → default ref.
func parseRemoteHeads(_ text: String, remotes: [RemoteName]) -> [RemoteName: String] {
    var heads: [RemoteName: String] = [:]
    for line in text.split(separator: "\n") {
        let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
        guard fields.count == 2, !fields[1].isEmpty else { continue }
        if let remote = remotes.first(where: { "refs/remotes/\($0.rawValue)/HEAD" == fields[0] }) {
            heads[remote] = String(fields[1])
        }
    }
    return heads
}

struct BranchComparison {
    let upstream: String
    let counts: [AheadBehind]
}

/// Parses `%(refname)%00%(upstream)%00%(ahead-behind:base)...` lines.
func parseBranchComparisons(_ text: String, baseCount: Int) -> [String: BranchComparison] {
    var result: [String: BranchComparison] = [:]
    for line in text.split(separator: "\n") {
        let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
        guard fields.count == baseCount + 2 else { continue }
        let counts = fields.dropFirst(2).compactMap(parseAheadBehindPair)
        guard counts.count == baseCount else { continue }
        result[String(fields[0])] = BranchComparison(upstream: String(fields[1]), counts: counts)
    }
    return result
}

/// Parses `git submodule status`: a status character, then the commit and path.
func parseSubmoduleStatus(_ text: String) -> SubmoduleSummary {
    var summary = SubmoduleSummary()
    for line in text.split(separator: "\n") {
        summary.total += 1
        switch line.first {
        case "-": summary.uninitialized += 1
        case "+": summary.outOfDate += 1
        case "U": summary.conflicted += 1
        default: break
        }
    }
    return summary
}

/// Parses `log --format=%h%x1f%an%x1f%ct%x1f%s`.
func parseCommits(_ text: String) -> [CommitSummary] {
    text.split(separator: "\n").compactMap { line in
        let fields = line.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4, let seconds = TimeInterval(fields[2]) else { return nil }
        return CommitSummary(hash: String(fields[0]), author: String(fields[1]),
                             date: Date(timeIntervalSince1970: seconds), subject: String(fields[3]))
    }
}

/// Parses `A B` (ahead-behind atom) or `A\tB` (rev-list --left-right --count).
func parseAheadBehindPair<S: StringProtocol>(_ text: S) -> AheadBehind? {
    let numbers = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).compactMap { Int($0) }
    guard numbers.count == 2 else { return nil }
    return AheadBehind(ahead: numbers[0], behind: numbers[1])
}

/// Parses `git worktree list --porcelain -z`: attribute records, each
/// worktree terminated by an empty record.
func parseWorktrees(_ data: Data) -> [WorktreeEntry] {
    var entries: [WorktreeEntry] = []
    var path: String?
    var head: WorktreeHead = .detached
    var isLocked = false
    var isPrunable = false
    for record in String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false) {
        if record.isEmpty {
            if let path { entries.append(WorktreeEntry(path: path, head: head, isLocked: isLocked, isPrunable: isPrunable)) }
            path = nil; head = .detached; isLocked = false; isPrunable = false
            continue
        }
        let parts = record.split(separator: " ", maxSplits: 1)
        switch parts[0] {
        case "worktree": path = parts.count > 1 ? String(parts[1]) : nil
        case "bare": head = .bare
        case "detached": head = .detached
        case "branch": head = .branch(String((parts.count > 1 ? parts[1] : "").replacing("refs/heads/", with: "", maxReplacements: 1)))
        case "locked": isLocked = true
        case "prunable": isPrunable = true
        default: break
        }
    }
    return entries
}
