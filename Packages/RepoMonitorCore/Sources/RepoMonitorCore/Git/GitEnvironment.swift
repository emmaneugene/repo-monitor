import Foundation

/// GUI apps inherit launchd's minimal environment, so the login shell's PATH
/// and agent sockets are resolved once.
public struct GitEnvironment: Sendable, Encodable {
    public enum Source: String, Sendable, Codable {
        case loginShell
        case processEnvironment
    }

    public let gitPath: String
    public let version: GitVersion
    public let source: Source
    let base: [String: String]

    private enum CodingKeys: String, CodingKey {
        case gitPath, version, source
    }

    /// `%(ahead-behind:)` in `for-each-ref` arrived in git 2.41.
    public static let minimumVersion = GitVersion(major: 2, minor: 41, patch: 0)

    public static func resolve(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Result<GitEnvironment, GitEnvironmentError> {
        let (base, source) = await loginShellEnvironment(fallback: processEnvironment)
        guard let git = findExecutable("git", searchPath: base["PATH"] ?? "") else {
            return .failure(.gitNotFound(searchPath: base["PATH"] ?? ""))
        }
        let output = await Subprocess.run(git, ["--version"], environment: base, directory: nil, timeout: .seconds(10))
        guard output.termination == .exited(0), let version = GitVersion.parse(output.stdoutText) else {
            return .failure(.versionUnreadable(gitPath: git.path, output: output.stdoutText + output.stderrText))
        }
        guard version >= minimumVersion else {
            return .failure(.gitTooOld(gitPath: git.path, found: version, required: minimumVersion))
        }
        return .success(GitEnvironment(gitPath: git.path, version: version, source: source, base: base))
    }

    private static let marker = "__REPO_MONITOR_ENV__"

    private static func loginShellEnvironment(fallback: [String: String]) async -> ([String: String], Source) {
        let shell = fallback["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let output = await Subprocess.run(
            URL(fileURLWithPath: shell),
            ["-l", "-c", "printf '\\0\(marker)\\0'; /usr/bin/env -0"],
            environment: fallback,
            directory: nil,
            timeout: .seconds(5)
        )
        guard output.termination == .exited(0) else { return (fallback, .processEnvironment) }
        let records = output.stdoutText.split(separator: "\0", omittingEmptySubsequences: false)
        guard let start = records.lastIndex(of: Substring(marker)) else { return (fallback, .processEnvironment) }
        var environment: [String: String] = [:]
        for record in records[(start + 1)...] {
            guard let equals = record.firstIndex(of: "=") else { continue }
            environment[String(record[..<equals])] = String(record[record.index(after: equals)...])
        }
        guard environment["PATH"] != nil else { return (fallback, .processEnvironment) }
        return (environment, .loginShell)
    }

    private static func findExecutable(_ name: String, searchPath: String) -> URL? {
        searchPath.split(separator: ":").lazy
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

public enum GitEnvironmentError: Error, Sendable, Codable, Equatable {
    case gitNotFound(searchPath: String)
    case versionUnreadable(gitPath: String, output: String)
    case gitTooOld(gitPath: String, found: GitVersion, required: GitVersion)
}

public struct GitVersion: Sendable, Codable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    /// Apple Git appends a vendor suffix: `2.39.5 (Apple Git-154)`.
    static func parse(_ text: String) -> GitVersion? {
        guard let token = text.split(separator: " ").dropFirst(2).first else { return nil }
        let numbers = token.split(separator: ".").prefix(3).map { Int($0.prefix { $0.isNumber }) }
        guard numbers.count >= 2, let major = numbers[0], let minor = numbers[1] else { return nil }
        return GitVersion(major: major, minor: minor, patch: numbers.count > 2 ? numbers[2] ?? 0 : 0)
    }

    public static func < (lhs: GitVersion, rhs: GitVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}
