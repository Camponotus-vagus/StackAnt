import Foundation
import StackAntCore

public struct FocusStackOutcome: Sendable, Equatable {
    public let output: URL
    /// True when the OpenCL failure triggered the one-time CPU retry.
    public let retriedWithoutOpenCL: Bool
    public let elapsed: Duration
}

/// Runs the focus-stack CLI as a cancellable async operation.
public struct FocusStackRunner: Sendable {
    private let tools: ToolLocator
    private let log: LogSink

    public init(tools: ToolLocator = .shared, log: @escaping LogSink = { _, _ in }) {
        self.tools = tools
        self.log = log
    }

    /// Stacks `frames` into a TIFF at `output`. Streams every output line to the log sink,
    /// reports progress 0...1 from "[N/M]" lines, and retries once with `--no-opencl` when the
    /// full log shows an OpenCL kernel failure (unless `compareMode`).
    public func stack(
        frames: [URL],
        output: URL,
        params: FocusStackParams = .init(),
        haloRadius: Int? = nil,
        extraCLI: String = "",
        compareMode: Bool = false,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> FocusStackOutcome {
        guard !frames.isEmpty else { throw StackAntError.stackingFailed("No frames to stack.") }
        guard let tool = tools.focusStack else {
            throw StackAntError.toolMissing(ToolLocator.installHint(for: "focus-stack"))
        }
        let clock = ContinuousClock()
        let started = clock.now
        let outURL = output.standardizedFileURL
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var current = params
        var retried = false
        while true {
            try? FileManager.default.removeItem(at: outURL) // a leftover must not pass for this run's result
            let attempt = try await runOnce(tool: tool, frames: frames, output: outURL, params: current,
                                            haloRadius: haloRadius, extraCLI: extraCLI, progress: progress)
            switch attempt {
            case .success:
                guard FileManager.default.fileExists(atPath: outURL.path) else {
                    throw StackAntError.stackingFailed("focus-stack reported success but no output file was found.")
                }
                progress(1)
                return FocusStackOutcome(output: outURL, retriedWithoutOpenCL: retried, elapsed: clock.now - started)
            case .failure(let message, let openCLSeen):
                try? FileManager.default.removeItem(at: outURL)
                let full = openCLSeen ? message + "\n" + FocusStackCommand.openCLMarker : message
                if FocusStackCommand.shouldRetryWithoutOpenCL(
                    log: full, compareMode: compareMode, alreadyRetried: retried, params: current, extraCLI: extraCLI
                ) {
                    log(.warning, "focus-stack failed on OpenCL; retrying once on the CPU (--no-opencl)")
                    retried = true
                    current.noOpenCL = true
                    progress(0)
                    continue
                }
                throw StackAntError.stackingFailed(message)
            }
        }
    }

    private enum Attempt {
        case success
        case failure(message: String, openCLSeen: Bool)
    }

    private func runOnce(
        tool: URL, frames: [URL], output: URL, params: FocusStackParams,
        haloRadius: Int?, extraCLI: String, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Attempt {
        let (workdir, names) = FocusStackCommand.splitCommonDirectory(frames)
        let args = try FocusStackCommand.arguments(
            frames: names, output: output.path, params: params, haloRadius: haloRadius, extraCLI: extraCLI
        )
        log(.info, "focus-stack " + args.map(FocusStackCommand.shellQuote).joined(separator: " "))
        progress(0)

        let state = LockedBox(LogState())
        let log = self.log
        let result = try await ProcessRunner.run(
            executable: tool, arguments: args, workingDirectory: workdir, environment: tools.environment()
        ) { line in
            state.mutate { s in
                s.append(line)
                // Scanned per line over the whole run: the signature can scroll past any tail.
                if !s.openCLSeen, FocusStackCommand.isOpenCLFailure(line) { s.openCLSeen = true }
            }
            log(.info, line)
            if let f = FocusStackCommand.progressFraction(in: line) { progress(f) }
        }
        if result.succeeded { return .success }
        let snapshot = state.value
        let tail = String(snapshot.tail.suffix(800))
        let how = result.terminatedBySignal ? "focus-stack crashed" : "focus-stack exited with code \(result.exitCode)"
        return .failure(message: "\(how):\n\(tail)", openCLSeen: snapshot.openCLSeen)
    }
}

private struct LogState: Sendable {
    var tail = ""
    var openCLSeen = false
    mutating func append(_ line: String) {
        tail += line + "\n"
        if tail.count > 8192 { tail = String(tail.suffix(8192)) }
    }
}
