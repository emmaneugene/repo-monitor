import Foundation

public struct ConfigError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        case unreadable
        /// The file changed since it was last loaded or saved; nothing was written.
        case changedOnDisk
        case writeFailed
    }

    public let kind: Kind
    public let message: String
    public var description: String { message }
}

/// Never overwrites changes the app hasn't loaded.
@MainActor
public final class ConfigStore {
    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("config.json") }
    /// File bytes as last loaded or saved; nil when the file did not exist.
    private var lastKnown: Data?
    private var events: FileEventStream?

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/<folder>`, or `REPO_MONITOR_SUPPORT_DIR` when set (used by tests).
    public static func defaultDirectory(
        folder: String = "repo-monitor", environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["REPO_MONITOR_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: expandPath(override))
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder)
    }

    /// A missing file is an empty configuration; any other read or parse failure is an error.
    public func load() -> Result<RepoMonitorConfig, ConfigError> {
        let data: Data?
        switch readDisk() {
        case .success(let value): data = value
        case .failure(let error): return .failure(error)
        }
        lastKnown = data
        guard let data else { return .success(RepoMonitorConfig()) }
        do {
            return .success(try JSONDecoder().decode(RepoMonitorConfig.self, from: data))
        } catch {
            return .failure(ConfigError(kind: .unreadable, message: "\(fileURL.path): \(describe(error))"))
        }
    }

    public func save(_ config: RepoMonitorConfig) -> Result<Void, ConfigError> {
        switch readDisk() {
        case .success(let current) where current != lastKnown:
            return .failure(ConfigError(kind: .changedOnDisk, message: "\(fileURL.path) changed on disk; reloaded it instead of saving."))
        case .failure(let error):
            return .failure(error)
        default:
            break
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder.encode(config) + Data("\n".utf8)
            try data.write(to: fileURL, options: .atomic)
            lastKnown = data
            return .success(())
        } catch {
            return .failure(ConfigError(kind: .writeFailed, message: "Could not save \(fileURL.path): \(error.localizedDescription)"))
        }
    }

    public func watch(onExternalChange: @escaping @MainActor () -> Void) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stream = FileEventStream { [weak self] _ in
            guard let self, case .success(let current) = self.readDisk(), current != self.lastKnown else { return }
            onExternalChange()
        }
        stream.watch([canonicalPath(directory.path)])
        events = stream
    }

    private func readDisk() -> Result<Data?, ConfigError> {
        do {
            return .success(try Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .success(nil)
        } catch {
            return .failure(ConfigError(kind: .unreadable, message: "Could not read \(fileURL.path): \(error.localizedDescription)"))
        }
    }

    private func describe(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else { return error.localizedDescription }
        switch decoding {
        case .dataCorrupted(let context), .keyNotFound(_, let context),
             .typeMismatch(_, let context), .valueNotFound(_, let context):
            let path = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }
}
