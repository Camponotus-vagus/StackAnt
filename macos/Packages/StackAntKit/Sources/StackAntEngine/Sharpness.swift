import Foundation
import StackAntCore

/// Laplacian-variance sharpness scoring (port of stackant/frame_filter.py).
public enum Sharpness {
    /// Variance of cv2.Laplacian(gray, CV_32F) (kernel [0 1 0; 1 -4 1; 0 1 0], reflect-101 borders)
    /// on the 8-bit-scale grayscale (0...255), after reducing the long edge to `maxEdge`.
    /// nil when the file cannot be decoded or the result is not finite.
    public static func laplacianVariance(url: URL, maxEdge: Int = 512) -> Double? {
        guard let gray = try? decodeGray(url, maxEdge: maxEdge, quantize8Bit: true) else { return nil }
        let v = laplacianVariance(plane: gray)
        return v.isFinite ? v : nil
    }

    /// Variance for a grayscale image given on the 0...255 scale.
    public static func laplacianVariance(width: Int, height: Int, pixels: [Float]) -> Double {
        precondition(pixels.count == width * height)
        let plane = Plane(width: width, height: height, zero: false)
        plane.p.update(from: pixels, count: pixels.count)
        return laplacianVariance(plane: plane)
    }

    static func laplacianVariance(plane g: Plane) -> Double {
        let w = g.width, h = g.height
        var sum = 0.0, sumSq = 0.0
        for y in 0..<h {
            let row = g.p + y * w
            let up = g.p + reflect101(y - 1, h) * w
            let down = g.p + reflect101(y + 1, h) * w
            for x in 0..<w {
                let l = row[reflect101(x - 1, w)], r = row[reflect101(x + 1, w)]
                let v = Double(up[x] + down[x] + l + r - 4 * row[x])
                sum += v
                sumSq += v * v
            }
        }
        let n = Double(w * h)
        let mean = sum / n
        return max(sumSq / n - mean * mean, 0)
    }

    /// Scores every frame concurrently (bounded by the core count), preserving input order.
    /// `progress` receives fractions 0...1 as frames complete.
    public static func score(
        urls: [URL],
        progress: @escaping @Sendable (StageProgress) -> Void
    ) async throws -> [FrameScore] {
        let total = urls.count
        if total == 0 { return [] }
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, total))
        var results = [Double?](repeating: nil, count: total)
        var done = 0
        try await withThrowingTaskGroup(of: (Int, Double?).self) { group in
            var next = 0
            func launch() {
                let index = next
                let url = urls[index]
                next += 1
                group.addTask {
                    if Task.isCancelled { throw StackAntError.cancelled }
                    return (index, laplacianVariance(url: url))
                }
            }
            while next < workers { launch() }
            while let (index, value) = try await group.next() {
                results[index] = value
                done += 1
                progress(StageProgress(fraction: Double(done) / Double(total), label: "Scoring frames"))
                if next < total { launch() }
            }
        }
        try cancellationCheck()
        return urls.enumerated().map { FrameScore(index: $0.offset, path: $0.element.path, score: results[$0.offset]) }
    }
}

func cancellationCheck() throws {
    if Task.isCancelled { throw StackAntError.cancelled }
}
