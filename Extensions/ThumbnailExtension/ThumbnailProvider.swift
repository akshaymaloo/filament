import QuickLookThumbnailing
import FilamentKit
import AppKit
import SceneKit
import Metal

private enum ThumbnailFailure: Error {
    case emptyModel
    case noMetalDevice
    case emptyRequestSize
    case snapshotFailed
}

final class ThumbnailProvider: QLThumbnailProvider {
    /// Wall-clock budget for the SceneKit fallback path (mesh parse +
    /// render); Quick Look kills extensions that run far longer than this,
    /// so bail out cooperatively well before that happens.
    private static let renderDeadline: TimeInterval = 20
    /// Above this, rendering (and even building the SceneKit geometry) gets
    /// noticeably slower; QL thumbnails don't need every triangle.
    private static let maxThumbnailTriangles = 3_000_000
    /// Meshes above this size get a cheaper antialiasing mode to keep the
    /// snapshot render within the time budget.
    private static let highTriangleAntialiasingThreshold = 1_000_000
    /// 3MF archive budgets, far below the loader defaults: Finder requests
    /// thumbnails for every file in view without the user asking.
    private static let maxModelPartBytes = 128 * 1024 * 1024
    private static let maxTotalUncompressedBytes = 256 * 1024 * 1024

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        // Fast path: draw the slicer-embedded PNG thumbnail directly, no mesh parsing.
        if let reply = fastPathReply(for: request) {
            handler(reply, nil)
            return
        }

        // Fallback: parse the mesh and render an offscreen SceneKit snapshot.
        do {
            let reply = try renderedSceneReply(for: request)
            handler(reply, nil)
        } catch {
            // Report the failure (rather than silent nil/nil) so Quick Look
            // falls back to the default file icon instead of retrying forever.
            handler(nil, error)
        }
    }

    private func fastPathReply(for request: QLFileThumbnailRequest) -> QLThumbnailReply? {
        let contextSize = request.maximumSize
        let maxPixelSize = Int((max(contextSize.width, contextSize.height) * request.scale).rounded(.up))
        var options = ThreeMFLoader.Options.thumbnailOnly
        options.maxTotalUncompressedBytes = Self.maxTotalUncompressedBytes
        guard
            let data = try? ModelLoader(options: options).extractPrimaryThumbnail(url: request.fileURL),
            let image = EmbeddedThumbnail.decode(data, maxPixelSize: maxPixelSize)
        else {
            return nil
        }

        return QLThumbnailReply(contextSize: contextSize) { () -> Bool in
            Self.drawAspectFit(image: image, in: contextSize)
            return true
        }
    }

    private func renderedSceneReply(for request: QLFileThumbnailRequest) throws -> QLThumbnailReply {
        guard let device = MTLCreateSystemDefaultDevice() else { throw ThumbnailFailure.noMetalDevice }
        let pixelSize = CGSize(
            width: request.maximumSize.width * request.scale,
            height: request.maximumSize.height * request.scale
        )
        guard pixelSize.width > 0, pixelSize.height > 0 else { throw ThumbnailFailure.emptyRequestSize }

        try ModelFileSizeLimit.thumbnail.check(url: request.fileURL)

        let deadline = Date().addingTimeInterval(Self.renderDeadline)
        var options = ThreeMFLoader.Options.default
        options.maxTriangles = Self.maxThumbnailTriangles
        options.maxModelPartBytes = Self.maxModelPartBytes
        options.maxTotalUncompressedBytes = Self.maxTotalUncompressedBytes
        let pastDeadline = { Date() > deadline }
        options.shouldCancel = pastDeadline

        let document = try ModelLoader(options: options).load(url: request.fileURL)
        // An empty model is a failure, not a blank render, so Finder keeps the generic icon.
        guard let plate = document.plates.first(where: { $0.mesh.triangleCount > 0 }) else {
            throw ThumbnailFailure.emptyModel
        }

        let scene = try plate.makeScene(shouldCancel: pastDeadline)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = scene.previewCameraNode

        let antialiasingMode: SCNAntialiasingMode =
            plate.mesh.triangleCount > Self.highTriangleAntialiasingThreshold ? .none : .multisampling4X
        let cgImage = renderer.snapshot(atTime: 0, with: pixelSize, antialiasingMode: antialiasingMode).cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        )
        guard let cgImage else { throw ThumbnailFailure.snapshotFailed }

        let contextSize = request.maximumSize
        return QLThumbnailReply(contextSize: contextSize) { () -> Bool in
            let context = NSGraphicsContext.current?.cgContext
            context?.draw(cgImage, in: CGRect(origin: .zero, size: contextSize))
            return true
        }
    }

    /// Draws `image` centered and aspect-fit within `size` in the current graphics context.
    private static func drawAspectFit(image: CGImage, in size: CGSize) {
        guard image.width > 0, image.height > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let imageSize = CGSize(width: image.width, height: image.height)

        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let drawSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(x: (size.width - drawSize.width) / 2, y: (size.height - drawSize.height) / 2)

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: origin, size: drawSize))
    }
}
