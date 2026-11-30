import Foundation
import StackAntCore

/// In-process Laplacian-pyramid focus stacker (port of stackant/pyramid_stacker.py).
///
/// Frames are loaded, aligned to the middle frame (Vision registration), turned into
/// weighted Laplacian pyramids and accumulated in index order, a bounded number at a
/// time, so memory stays proportional to the number of in-flight frames rather than
/// to the stack size.
public enum PyramidStacker {
    /// Stacks `frameURLs` into a 16-bit RGB TIFF at `outputURL` and returns its size.
    ///
    /// - Throws: `StackAntError.cancelled` when the calling task is cancelled,
    ///   `.unreadableInput` for a frame that cannot be decoded, `.stackingFailed` otherwise.
    public static func stack(
        frameURLs: [URL],
        params: PyramidParams,
        outputURL: URL,
        progress: @escaping @Sendable (StageProgress) -> Void,
        log: @escaping LogSink
    ) async throws -> (width: Int, height: Int) {
        guard !frameURLs.isEmpty else { throw StackAntError.stackingFailed("at least one input frame is required") }
        try cancellationCheck()
        let n = frameURLs.count
        let referenceIndex = n / 2

        progress(StageProgress(fraction: 0, label: "Reading reference frame"))
        let reference = try decodePlanes(frameURLs[referenceIndex])
        let width = reference.planes[0].width, height = reference.planes[0].height
        let levels = params.depth.flatMap { $0 > 0 ? $0 : nil } ?? autoPyramidDepth(width: width, height: height)
        let radius = max(params.guidedRadius, 0)

        var alignmentReference: AlignmentReference?
        if params.align && n > 1 {
            let gray = grayPlane(r: reference.planes[0], g: reference.planes[1], b: reference.planes[2])
            alignmentReference = AlignmentReference(referenceGray: gray)
            if alignmentReference == nil { log(.warning, "Could not prepare the alignment reference; frames are stacked unaligned.") }
        }
        log(.info, "Pyramid stack: \(n) frames, \(width)x\(height), \(levels) levels, guided radius \(radius), alignment \(alignmentReference != nil ? "Vision" : "off")")

        let counters = RunCounters()
        let accumulator = FusionAccumulator { committed in
            let fraction = 0.05 + 0.85 * Double(committed) / Double(n)
            progress(StageProgress(fraction: fraction, label: "Aligning + fusing frames"))
        }
        let referenceBox = TakeOnce(reference.planes)
        let context = FrameContext(
            urls: frameURLs, referenceIndex: referenceIndex, width: width, height: height,
            levels: levels, radius: radius, alignment: alignmentReference, referenceBox: referenceBox,
            counters: counters, log: log
        )

        let window = concurrencyWindow(pixels: width * height)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            func launch() {
                let index = next
                next += 1
                group.addTask {
                    let payload = try processFrame(index: index, context: context)
                    accumulator.submit(index: index, payload: payload)
                }
            }
            progress(StageProgress(fraction: 0.05, label: "Aligning + fusing frames"))
            while next < min(window, n) { launch() }
            while try await group.next() != nil {
                if next < n { launch() }
            }
        }
        try cancellationCheck()

        let dropped = counters.dropped
        if n > 1 && dropped == n - 1 {
            throw StackAntError.stackingFailed("All \(n - 1) non-reference frames failed alignment. Subject may be moving.")
        }
        if dropped > 0 {
            progress(StageProgress(fraction: 0.9, label: "Dropped \(dropped) misaligned frame(s)"))
            log(.warning, "Dropped \(dropped) misaligned frame(s).")
        }
        if alignmentReference != nil {
            log(.info, counters.summary())
        }

        progress(StageProgress(fraction: 0.92, label: "Collapsing pyramid"))
        guard let fused = accumulator.finish() else {
            throw StackAntError.stackingFailed("no frame contributed to the result")
        }
        try cancellationCheck()
        progress(StageProgress(fraction: 0.95, label: "Writing output"))
        try writeTIFF(planes: fused, bits: 16, to: outputURL)
        progress(StageProgress(fraction: 1, label: "Done"))
        return (width, height)
    }

    /// Frames processed concurrently: bounded by cores (one is left to the UI) and by a
    /// memory budget, since a frame in flight costs roughly 70 bytes per pixel.
    static func concurrencyWindow(pixels: Int) -> Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let budget = min(Double(ProcessInfo.processInfo.physicalMemory) / 8, 4.0 * 1024 * 1024 * 1024)
        let byMemory = Int(budget / (Double(pixels) * 72))
        return max(1, min(max(cores - 1, 1), byMemory))
    }
}

private struct FrameContext: Sendable {
    let urls: [URL]
    let referenceIndex: Int
    let width: Int
    let height: Int
    let levels: Int
    let radius: Int
    let alignment: AlignmentReference?
    let referenceBox: TakeOnce
    let counters: RunCounters
    let log: LogSink
}

/// Loads, aligns and weights one frame; nil means the frame was dropped.
private func processFrame(index: Int, context c: FrameContext) throws -> FramePayload? {
    try cancellationCheck()
    var planes: [Plane]
    var mask: Plane?
    if index == c.referenceIndex {
        guard let taken = c.referenceBox.take() else {
            throw StackAntError.stackingFailed("reference frame already consumed")
        }
        planes = taken
    } else {
        planes = try decodePlanes(c.urls[index]).planes
        guard planes[0].width == c.width, planes[0].height == c.height else {
            throw StackAntError.stackingFailed(
                "the pyramid stacker requires same-size frames; \(c.urls[index].lastPathComponent) is \(planes[0].width)x\(planes[0].height), expected \(c.width)x\(c.height)")
        }
        try cancellationCheck()
        if let alignment = c.alignment {
            let gray = grayPlane(r: planes[0], g: planes[1], b: planes[2])
            let estimate: AlignmentEstimate?
            do {
                estimate = try Alignment.estimate(reference: alignment, movingGray: gray)
            } catch {
                c.log(.warning, "\(c.urls[index].lastPathComponent): registration failed (\(error.localizedDescription))")
                estimate = nil
            }
            guard let estimate else {
                c.counters.recordDropped()
                c.log(.warning, "Dropped \(c.urls[index].lastPathComponent): alignment failed")
                return nil
            }
            // A sub-0.02 px correction is below what bilinear resampling can express; skip the blur.
            if maxCornerDisplacement(estimate.matrix, width: c.width, height: c.height) < 0.02 {
                c.counters.record(.identity)
            } else {
                c.counters.record(estimate.kind)
                let warped = warpInverse(planes: planes, matrix: estimate.matrix, width: c.width, height: c.height)
                planes = warped.planes
                mask = warped.mask
            }
        }
    }
    try cancellationCheck()
    return weightedPyramid(planes: planes, mask: mask, levels: c.levels, guidedRadius: c.radius)
}

private final class RunCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [AlignmentKind: Int] = [:]
    private var droppedCount = 0

    func record(_ kind: AlignmentKind) {
        lock.lock()
        kinds[kind, default: 0] += 1
        lock.unlock()
    }

    func recordDropped() {
        lock.lock()
        droppedCount += 1
        lock.unlock()
    }

    var dropped: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedCount
    }

    func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        let parts = [AlignmentKind.homography, .translation, .identity].compactMap { kind in
            kinds[kind].map { "\($0) \(kind.rawValue)" }
        }
        return "Alignment: " + (parts.isEmpty ? "no frames aligned" : parts.joined(separator: ", "))
    }
}

private final class TakeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [Plane]?
    init(_ value: [Plane]) { self.value = value }
    func take() -> [Plane]? {
        lock.lock()
        defer { lock.unlock() }
        let v = value
        value = nil
        return v
    }
}
