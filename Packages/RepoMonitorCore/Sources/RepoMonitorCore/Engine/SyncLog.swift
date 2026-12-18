import Foundation
import Observation

public struct SyncLogEntry: Sendable, Codable, Identifiable, Equatable {
    public enum Action: String, Sendable, Codable { case fetch, fastForward, updateBranch, skip }
    public enum Trigger: String, Sendable, Codable { case manual, scheduled }
    public enum Level: String, Sendable, Codable { case info, warning, error }

    public let id: UUID
    public let date: Date
    public let repo: String
    public let action: Action
    public let trigger: Trigger
    public let level: Level
    public let message: String

    public init(date: Date, repo: String, action: Action, trigger: Trigger, level: Level, message: String) {
        self.id = UUID()
        self.date = date
        self.repo = repo
        self.action = action
        self.trigger = trigger
        self.level = level
        self.message = message
    }
}

/// JSON Lines, rotated to `sync-log.1.jsonl` past `maxBytes`.
@MainActor
@Observable
public final class SyncLog {
    public private(set) var entries: [SyncLogEntry] = []
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let maxBytes = 2_000_000
    @ObservationIgnored private let memoryLimit = 1_000

    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("sync-log.jsonl")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            entries = text.split(separator: "\n").suffix(memoryLimit)
                .compactMap { try? decoder.decode(SyncLogEntry.self, from: Data($0.utf8)) }
        }
    }

    public func append(_ entry: SyncLogEntry) {
        entries.append(entry)
        if entries.count > memoryLimit { entries.removeFirst(entries.count - memoryLimit) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let line = try? encoder.encode(entry) else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = try? manager.attributesOfItem(atPath: fileURL.path)[.size] as? Int, size > maxBytes {
            let rotated = fileURL.deletingLastPathComponent().appendingPathComponent("sync-log.1.jsonl")
            try? manager.removeItem(at: rotated)
            try? manager.moveItem(at: fileURL, to: rotated)
        }
        if !manager.fileExists(atPath: fileURL.path) { manager.createFile(atPath: fileURL.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line + Data("\n".utf8))
    }
}
