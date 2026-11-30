import CoreGraphics
import Foundation
import StackAntPipeline

private final class ImageBox: Sendable {
    let image: CGImage?
    init(_ image: CGImage?) { self.image = image }
}

/// Decodes filmstrip thumbnails off the main thread and keeps them in an NSCache.
final class ThumbnailCache: Sendable {
    static let shared = ThumbnailCache()
    static let maxPixels = 192

    nonisolated(unsafe) private let cache: NSCache<NSURL, ImageBox> = {
        let c = NSCache<NSURL, ImageBox>()
        c.countLimit = 2000
        return c
    }()

    /// Replaceable for UI demos and tests.
    nonisolated(unsafe) static var provider: @Sendable (URL, Int) -> CGImage? = { url, px in
        PipelineRunner.thumbnail(of: url, maxPixels: px)
    }

    func image(for url: URL) async -> CGImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit.image }
        let provider = Self.provider
        let image = await Task.detached(priority: .utility) {
            provider(url, Self.maxPixels)
        }.value
        cache.setObject(ImageBox(image), forKey: url as NSURL)
        return image
    }

    func removeAll() { cache.removeAllObjects() }
}
