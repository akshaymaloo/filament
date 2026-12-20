import SwiftUI
import SceneKit
import FilamentKit

/// Wraps an `SCNView` configured for interactive orbit/pan/zoom of a build plate.
struct SceneKitView: NSViewRepresentable {
    let plate: BuildPlate
    /// Position of `plate` in the document. Plate ids from a file are not
    /// guaranteed unique, so the index is what identifies the selection.
    let plateIndex: Int
    var useModelColors: Bool = true
    var isDark: Bool = false
    /// Identity of the loaded document; changing it forces a scene rebuild even
    /// when the new document's plate shares an index with the old one.
    var documentToken: Int = 0

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> SCNView {
        let view = ModelSCNView()
        let doubleClick = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.resetCamera))
        doubleClick.numberOfClicksRequired = 2
        view.addGestureRecognizer(doubleClick)
        context.coordinator.scnView = view
        context.coordinator.show(plate: plate, key: sceneKey, isDark: isDark)
        return view
    }

    func updateNSView(_ nsView: SCNView, context: Context) {
        context.coordinator.show(plate: plate, key: sceneKey, isDark: isDark)
    }

    private var sceneKey: Coordinator.SceneKey {
        Coordinator.SceneKey(plateIndex: plateIndex, documentToken: documentToken, useModelColors: useModelColors)
    }

    @MainActor
    final class Coordinator {
        /// The inputs that change the scene's geometry or materials; the
        /// light/dark backdrop is recolored in place instead.
        struct SceneKey: Equatable {
            let plateIndex: Int
            let documentToken: Int
            let useModelColors: Bool
        }

        weak var scnView: ModelSCNView?
        private var sceneKey: SceneKey?
        private var isDark = false
        private var buildTask: Task<Void, Never>?

        /// Shows `plate`, building its scene off the main thread (large meshes
        /// take seconds) only when `key` changed; SwiftUI calls this for
        /// unrelated state updates too.
        func show(plate: BuildPlate, key: SceneKey, isDark: Bool) {
            if isDark != self.isDark {
                self.isDark = isDark
                scnView?.scene?.background.contents = backgroundColor
            }
            guard key != sceneKey else { return }
            sceneKey = key

            let style = PreviewStyle.studio(useModelColors: key.useModelColors, isDark: isDark)
            buildTask?.cancel()
            buildTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let scene = try? plate.makeScene(style: style, shouldCancel: { Task.isCancelled }) else { return }
                await self?.present(scene, for: key)
            }
        }

        private func present(_ scene: SCNScene, for key: SceneKey) {
            guard !Task.isCancelled, key == sceneKey else { return }
            scene.background.contents = backgroundColor
            scnView?.display(scene: scene)
        }

        private var backgroundColor: NSColor {
            PreviewStyle.studio(useModelColors: true, isDark: isDark).backgroundColor
        }

        /// Discards any orbit/pan/zoom the user applied by restoring the
        /// current camera to its initial framing.
        @objc func resetCamera() {
            scnView?.resetView()
        }
    }
}
