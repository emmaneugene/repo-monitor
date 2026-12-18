import Foundation

public enum SyncPolicy: String, Sendable, Codable, CaseIterable {
    case manual
    case autoFetch
    case autoSync
}

public enum LowPowerBehavior: String, Sendable, Codable, CaseIterable {
    case slowDown
    case pause
    case ignore
}

/// `config.json`. Every key except a repo's `path` is optional.
public struct RepoMonitorConfig: Sendable, Codable, Equatable {
    public var settings = AppSettings()
    public var repos: [TrackedRepo] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        settings = try c.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
        repos = try c.decodeIfPresent([TrackedRepo].self, forKey: .repos) ?? []
    }
}

public struct AppSettings: Sendable, Codable, Equatable {
    public var fetchIntervalMinutes = 15
    public var maxConcurrentFetches = 4
    public var lowPower = LowPowerBehavior.slowDown
    /// Applies to manual and scheduled fast-forwards.
    public var updateDefaultBranch = true
    public var terminalApp = "com.superlogical.rex"
    public var editorApp = "dev.zed.Zed"

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        fetchIntervalMinutes = max(1, try c.decodeIfPresent(Int.self, forKey: .fetchIntervalMinutes) ?? d.fetchIntervalMinutes)
        maxConcurrentFetches = min(16, max(1, try c.decodeIfPresent(Int.self, forKey: .maxConcurrentFetches) ?? d.maxConcurrentFetches))
        lowPower = try c.decodeIfPresent(LowPowerBehavior.self, forKey: .lowPower) ?? d.lowPower
        updateDefaultBranch = try c.decodeIfPresent(Bool.self, forKey: .updateDefaultBranch) ?? d.updateDefaultBranch
        terminalApp = try c.decodeIfPresent(String.self, forKey: .terminalApp) ?? d.terminalApp
        editorApp = try c.decodeIfPresent(String.self, forKey: .editorApp) ?? d.editorApp
    }
}

public struct TrackedRepo: Sendable, Codable, Equatable {
    public var path: String
    public var policy = SyncPolicy.autoFetch
    public var tags: [String] = []

    public init(path: String) { self.path = path }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        policy = try c.decodeIfPresent(SyncPolicy.self, forKey: .policy) ?? .autoFetch
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
    }
}

public func expandPath(_ path: String) -> String {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
}

/// Resolves symlinks the way FSEvents reports paths (`/private/var`, not `/var`).
func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

public func abbreviatePath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}
