import Darwin
import Foundation
import StackAntCore

public struct ProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let terminatedBySignal: Bool
    public let timedOut: Bool
    public var succeeded: Bool { exitCode == 0 && !terminatedBySignal && !timedOut }
}

/// Runs an external tool without blocking any thread: stdout and stderr are merged
/// into one pipe, drained through a readability handler and delivered line by line
/// (split on \n and \r, because ffmpeg overwrites its progress line with \r).
/// Task cancellation kills the process (SIGKILL) and throws `StackAntError.cancelled`.
public enum ProcessRunner {
    public static func run(
        executable: URL,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval? = nil,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> ProcessResult {
        let session = ProcessSession(onLine: onLine)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                session.start(
                    continuation, executable: executable, arguments: arguments,
                    workingDirectory: workingDirectory, environment: environment, timeout: timeout
                )
            }
        } onCancel: {
            session.cancel()
        }
    }
}

extension ProcessRunner {
    /// Children that are running right now, by pid. Quitting the app runs atexit handlers but
    /// cancels no Task, so without this a focus-stack or ffmpeg child would outlive the app.
    private static let live = LockedBox<[pid_t: [String]]>([:])
    private static let exitHook: Void = { atexit { ProcessRunner.killLiveChildren() } }()

    static func register(pid: pid_t, arguments: [String]) {
        _ = exitHook
        live.mutate { $0[pid] = arguments }
    }

    static func unregister(pid: pid_t) {
        live.mutate { _ = $0.removeValue(forKey: pid) }
    }

    /// SIGKILLs every live child whose arguments match.
    static func killLiveChildren(matching predicate: ([String]) -> Bool = { _ in true }) {
        for (pid, arguments) in live.value where predicate(arguments) { kill(pid, SIGKILL) }
    }

    static func liveChildren(matching predicate: ([String]) -> Bool = { _ in true }) -> Int {
        live.value.values.filter(predicate).count
    }
}

struct LineSplitter {
    private var buffer = Data()

    mutating func feed(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        var start = buffer.startIndex
        var i = buffer.startIndex
        while i < buffer.endIndex {
            let byte = buffer[i]
            if byte == 0x0A || byte == 0x0D {
                if i > start { lines.append(String(decoding: buffer[start..<i], as: UTF8.self)) }
                start = buffer.index(after: i)
            }
            i = buffer.index(after: i)
        }
        buffer = Data(buffer[start...])
        return lines
    }

    mutating func flush() -> String? {
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : String(decoding: buffer, as: UTF8.self)
    }
}

private final class ProcessSession: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private let pipe = Pipe()
    private let onLine: @Sendable (String) -> Void
    private var splitter = LineSplitter()
    private var continuation: CheckedContinuation<ProcessResult, any Error>?
    private var cancelled = false
    private var timedOut = false
    private var launched = false
    private var terminated = false
    private var eof = false
    private var finished = false

    init(onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }

    func start(
        _ cont: CheckedContinuation<ProcessResult, any Error>,
        executable: URL, arguments: [String], workingDirectory: URL?,
        environment: [String: String]?, timeout: TimeInterval?
    ) {
        lock.lock()
        if cancelled {
            lock.unlock()
            cont.resume(throwing: StackAntError.cancelled)
            return
        }
        continuation = cont
        lock.unlock()

        process.executableURL = executable
        process.arguments = arguments
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            receive(handle.availableData)
        }
        process.terminationHandler = { [self] _ in processTerminated() }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            lock.lock()
            finished = true
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(throwing: StackAntError.toolMissing("could not run \(executable.lastPathComponent): \(error.localizedDescription)"))
            return
        }
        // Without this the parent's copy of the write end keeps the pipe open and EOF never arrives.
        try? pipe.fileHandleForWriting.close()

        lock.lock()
        if !terminated { ProcessRunner.register(pid: process.processIdentifier, arguments: arguments) }
        launched = true
        let killNow = cancelled
        lock.unlock()
        if killNow { killProcess() }
        if let timeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
                lock.lock()
                let running = !terminated && !finished
                if running { timedOut = true }
                lock.unlock()
                if running { killProcess() }
            }
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = launched && !terminated
        lock.unlock()
        if running { killProcess() }
    }

    private func killProcess() {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    private func receive(_ data: Data) {
        if data.isEmpty {
            pipe.fileHandleForReading.readabilityHandler = nil
            lock.lock()
            eof = true
            lock.unlock()
            finishIfDone()
            return
        }
        lock.lock()
        let lines = splitter.feed(data)
        lock.unlock()
        for line in lines { onLine(line) }
    }

    private func processTerminated() {
        lock.lock()
        terminated = true
        ProcessRunner.unregister(pid: process.processIdentifier)
        lock.unlock()
        finishIfDone()
        // A grandchild that inherited the pipe could hold it open forever.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [self] in finish(force: true) }
    }

    private func finishIfDone() {
        lock.lock()
        let done = terminated && eof
        lock.unlock()
        if done { finish(force: false) }
    }

    private func finish(force: Bool) {
        lock.lock()
        if finished || (force && !terminated) {
            lock.unlock()
            return
        }
        finished = true
        let rest = splitter.flush()
        let c = continuation
        continuation = nil
        let wasCancelled = cancelled
        let wasTimedOut = timedOut
        lock.unlock()

        pipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        if let rest { onLine(rest) }
        if wasCancelled {
            c?.resume(throwing: StackAntError.cancelled)
        } else {
            c?.resume(returning: ProcessResult(
                exitCode: process.terminationStatus,
                terminatedBySignal: process.terminationReason == .uncaughtSignal,
                timedOut: wasTimedOut
            ))
        }
    }
}
