import Foundation
import StackAntCore

public struct ToolStatus: Sendable, Equatable {
    public let name: String
    public let path: URL?
    public let version: String?
    public var present: Bool { path != nil }
}

/// Finds external tools. A GUI app inherits a minimal PATH (no Homebrew, no
/// ~/.local/bin), so well-known directories are searched after the real PATH.
public struct ToolLocator: Sendable {
    public static let extraDirectories = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    public static let requiredTools = ["ffmpeg", "focus-stack"]
    public static let shared = ToolLocator()

    public let directories: [String]

    /// - Parameters:
    ///   - searchDirectories: replaces the whole search list (used by tests).
    ///   - path: PATH value to start from; defaults to the process environment.
    public init(searchDirectories: [String]? = nil, path: String? = nil) {
        if let searchDirectories {
            directories = searchDirectories
            return
        }
        let base = (path ?? ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        var seen = Set<String>()
        var result: [String] = []
        for raw in base + Self.extraDirectories {
            let dir = (raw as NSString).expandingTildeInPath
            if !dir.isEmpty, seen.insert(dir).inserted { result.append(dir) }
        }
        directories = result
    }

    public func locate(_ name: String) -> URL? {
        let fm = FileManager.default
        for dir in directories {
            let candidate = (dir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue,
               fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).resolvingSymlinksInPath()
            }
        }
        return nil
    }

    public var ffmpeg: URL? { locate("ffmpeg") }
    public var ffprobe: URL? { locate("ffprobe") }
    public var focusStack: URL? { locate("focus-stack") }

    /// Process environment with the search directories appended to PATH, so child
    /// tools (focus-stack shells out to nothing, ffmpeg to nothing, but dylib
    /// wrappers might) resolve siblings the same way.
    public func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in directories where !parts.contains(dir) { parts.append(dir) }
        env["PATH"] = parts.joined(separator: ":")
        return env
    }

    /// First line of `<tool> --version` (ffmpeg wants `-version`), nil on failure or timeout.
    public func version(of tool: URL) async -> String? {
        let flag = tool.lastPathComponent == "ffmpeg" || tool.lastPathComponent == "ffprobe" ? "-version" : "--version"
        let lines = LockedBox<[String]>([])
        let result = try? await ProcessRunner.run(
            executable: tool, arguments: [flag], environment: environment(), timeout: 5
        ) { line in lines.mutate { $0.append(line) } }
        guard let result, !result.timedOut else { return nil }
        return lines.value.first(where: { !$0.isEmpty })
    }

    public func check() async -> [ToolStatus] {
        var out: [ToolStatus] = []
        for name in Self.requiredTools {
            let path = locate(name)
            let version = if let path { await self.version(of: path) } else { String?.none }
            out.append(ToolStatus(name: name, path: path, version: version))
        }
        return out
    }

    public static func installHint(for tool: String) -> String {
        switch tool {
        case "ffmpeg":
            "ffmpeg (Homebrew): brew install ffmpeg"
        case "focus-stack":
            "focus-stack: download focus-stack_MacOSX.zip from https://github.com/PetteriAimonen/focus-stack/releases, "
                + "then link the binary: mkdir -p ~/.local/bin && ln -s /path/to/focus-stack.app/Contents/MacOS/focus-stack ~/.local/bin/focus-stack"
        default:
            "\(tool): install it and add it to PATH."
        }
    }
}

/// Tiny lock-protected value holder for state shared with @Sendable callbacks.
public final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    public init(_ value: Value) { stored = value }
    public var value: Value {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    public func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&stored)
    }
}
