import Foundation

public enum Termination: Sendable, Equatable, Codable {
    case exited(Int32)
    case signaled(Int32)
    case timedOut
    case launchFailed(String)
}

struct SubprocessOutput: Sendable {
    let termination: Termination
    let stdout: Data
    let stderr: Data

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// The child leads its own process group (Foundation's default), so timeout
/// and cancellation also stop helpers such as `ssh`.
enum Subprocess {
    static func run(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String],
        directory: URL?,
        timeout: Duration
    ) async -> SubprocessOutput {
        let child = Child(executable, arguments, environment: environment, directory: directory)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                child.start(timeout: timeout) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            child.stop(reason: .cancelled)
        }
    }
}

private final class Child: @unchecked Sendable {
    enum StopReason { case timedOut, cancelled }

    private let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var exited = false
    private var stdoutClosed = false
    private var stderrClosed = false
    private var stdoutData = Data()
    private var stderrData = Data()
    private var stopReason: StopReason?
    private var timeout: DispatchWorkItem?
    private var completion: (@Sendable (SubprocessOutput) -> Void)?

    init(_ executable: URL, _ arguments: [String], environment: [String: String], directory: URL?) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
    }

    func start(timeout duration: Duration, completion: @escaping @Sendable (SubprocessOutput) -> Void) {
        lock.withLock { self.completion = completion }
        stdout.fileHandleForReading.readabilityHandler = { [self] handle in consume(handle.availableData, isStdout: true) }
        stderr.fileHandleForReading.readabilityHandler = { [self] handle in consume(handle.availableData, isStdout: false) }
        process.terminationHandler = { [self] _ in
            lock.withLock { exited = true }
            finishIfDone()
        }
        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            lock.withLock { self.completion = nil }
            completion(SubprocessOutput(termination: .launchFailed("\(error)"), stdout: Data(), stderr: Data()))
            return
        }
        let item = DispatchWorkItem { [weak self] in self?.stop(reason: .timedOut) }
        let cancelledEarly = lock.withLock { () -> Bool in
            pid = process.processIdentifier
            timeout = item
            return stopReason != nil
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + duration.timeInterval, execute: item)
        if cancelledEarly { escalate() }
    }

    func stop(reason: StopReason) {
        let shouldSignal = lock.withLock { () -> Bool in
            guard !exited, stopReason == nil else { return false }
            stopReason = reason
            return pid != 0
        }
        if shouldSignal { escalate() }
    }

    private func consume(_ data: Data, isStdout: Bool) {
        if data.isEmpty {
            (isStdout ? stdout : stderr).fileHandleForReading.readabilityHandler = nil
        }
        lock.withLock {
            switch (isStdout, data.isEmpty) {
            case (true, true): stdoutClosed = true
            case (true, false): stdoutData.append(data)
            case (false, true): stderrClosed = true
            case (false, false): stderrData.append(data)
            }
        }
        finishIfDone()
    }

    private func finishIfDone() {
        let ready = lock.withLock { () -> (@Sendable (SubprocessOutput) -> Void, StopReason?, Data, Data)? in
            guard exited, stdoutClosed, stderrClosed, let completion else { return nil }
            self.completion = nil
            timeout?.cancel()
            timeout = nil
            return (completion, stopReason, stdoutData, stderrData)
        }
        guard let (completion, reason, out, err) = ready else { return }
        process.terminationHandler = nil
        try? stdout.fileHandleForReading.close()
        try? stderr.fileHandleForReading.close()
        let termination: Termination = switch (reason, process.terminationReason) {
        case (.timedOut, _): .timedOut
        case (_, .uncaughtSignal): .signaled(process.terminationStatus)
        default: .exited(process.terminationStatus)
        }
        completion(SubprocessOutput(termination: termination, stdout: out, stderr: err))
    }

    /// SIGTERM to the group, then SIGKILL if it is still running 3 s later.
    private func escalate() {
        signalGroup(SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in self?.signalGroup(SIGKILL) }
    }

    /// Signals only while the child has not exited, so a reused pid is never hit.
    private func signalGroup(_ signal: Int32) {
        lock.withLock {
            if !exited, pid > 0 { kill(-pid, signal) }
        }
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
