import Darwin
import Foundation
import StackAntCore
import StackAntEngine
import StackAntIO
import StackAntLogic

@_exported import StackAntCore

extension PipelineRunner {
    func checkCancelled() throws {
        if Task.isCancelled { throw StackAntError.cancelled }
    }

    /// Maps Swift's `CancellationError` onto the app's own cancelled error so callers match one case.
    static func normalize(_ error: Error) -> Error {
        error is CancellationError ? StackAntError.cancelled : error
    }

    /// Resolves `.auto` with the Python `choose_method` rule and downgrades to pyramid when
    /// focus-stack is not installed. An explicit `.focusStack` is left alone: the runner then
    /// reports the missing tool.
    func resolveMethod(_ method: StackMethod, frames: [URL], first: URL) throws -> StackMethod {
        guard method == .auto else { return method }
        let size = FolderLoader.imageSize(of: first) ?? (width: 1920, height: 1080)
        let chosen: StackMethod
        do {
            chosen = try MethodChooser.choose(frameCount: frames.count, width: size.width, height: size.height)
        } catch {
            throw StackAntError.stackingFailed("\(error)")
        }
        if chosen == .focusStack && tools.focusStack == nil {
            log(.warning, "[auto] focus-stack is not installed; using pyramid for \(frames.count) frames at \(size.width)x\(size.height)")
            return .pyramid
        }
        log(.info, "[auto] \(chosen.rawValue) for \(frames.count) frames at \(size.width)x\(size.height)")
        return chosen
    }

    /// focus-stack writes 8-bit TIFFs from 8-bit frames; the pipeline contract is a 16-bit result,
    /// so those are widened losslessly (v * 257). Returns the image size.
    @concurrent
    static func ensure16Bit(_ url: URL) async throws -> (width: Int, height: Int) {
        let decoded: (image: RGBImage, sixteenBit: Bool)
        do { decoded = try ImageFile.loadWithDepth(url) } catch {
            throw StackAntError.stackingFailed("focus-stack wrote an unreadable result: \(error.localizedDescription)")
        }
        if !decoded.sixteenBit {
            do { try ImageFile.save16BitTIFF(decoded.image, to: url) } catch {
                throw StackAntError.stackingFailed("cannot widen the focus-stack result to 16 bit: \(error.localizedDescription)")
            }
        }
        return (decoded.image.width, decoded.image.height)
    }

    // MARK: process-wide cleanup

    // Runners clean up in deinit and on cleanup(); this registry only covers a process that
    // exits (or the CLI is interrupted) while a runner is still alive.
    private static let registry = LockedBox<[TempWorkspace]>([])
    private static let exitHook: Void = { atexit { PipelineRunner.cleanupAllWorkspaces() } }()

    static func registerWorkspace(_ workspace: TempWorkspace) -> TempWorkspace {
        _ = exitHook
        registry.mutate { $0.append(workspace) }
        return workspace
    }

    static func unregisterWorkspace(_ workspace: TempWorkspace) {
        registry.mutate { $0.removeAll { $0 === workspace } }
    }

    static func cleanupAllWorkspaces() {
        for workspace in registry.value { workspace.cleanupAll() }
    }
}
