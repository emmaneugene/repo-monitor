import Foundation

struct GitOutput: Sendable {
    let command: [String]
    let termination: Termination
    let stdout: Data
    let stderr: String

    var succeeded: Bool { termination == .exited(0) }
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
}

/// `safe.bareRepository=explicit` requires `--git-dir` for bare repositories.
public enum RepoLocation: Sendable, Equatable {
    case workTree(URL)
    case bare(URL)

    public static func detect(_ url: URL) -> RepoLocation {
        let manager = FileManager.default
        let hasLayout = ["HEAD", "objects", "refs"].allSatisfy { manager.fileExists(atPath: url.appendingPathComponent($0).path) }
        let hasDotGit = manager.fileExists(atPath: url.appendingPathComponent(".git").path)
        return hasLayout && !hasDotGit ? .bare(url) : .workTree(url)
    }
}

public struct GitRunner: Sendable {
    public let environment: GitEnvironment

    public init(environment: GitEnvironment) {
        self.environment = environment
    }

    func run(_ command: GitCommand, in location: RepoLocation) async -> GitOutput {
        let arguments: [String]
        let directory: URL
        switch location {
        case .workTree(let url):
            arguments = command.arguments
            directory = url
        case .bare(let url):
            arguments = ["--git-dir=\(url.path)"] + command.arguments
            directory = url
        }
        let output = await Subprocess.run(
            URL(fileURLWithPath: environment.gitPath),
            arguments,
            environment: processEnvironment(for: command),
            directory: directory,
            timeout: command.timeout
        )
        return GitOutput(command: arguments, termination: output.termination,
                         stdout: output.stdout, stderr: output.stderrText)
    }

    private func processEnvironment(for command: GitCommand) -> [String: String] {
        var env = environment.base
        for inherited in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"] {
            env[inherited] = nil
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["LC_ALL"] = "C"
        let userSSH = env["GIT_SSH_COMMAND"] != nil || env["GIT_SSH"] != nil
        if command.sshMode == .batchDefault, !userSSH {
            env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o ConnectTimeout=15"
        }
        return env
    }
}
