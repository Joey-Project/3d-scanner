import MetalKit
import RoomTwinCore
import SwiftUI

public struct MetalCameraView: UIViewRepresentable {
    @ObservedObject var captureController: ARKitCaptureController

    public func makeCoordinator() -> Coordinator {
        Coordinator(captureController: captureController)
    }

    public func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.renderer?.device ?? MTLCreateSystemDefaultDevice()
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearDepth = 1.0
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = true
        view.delegate = context.coordinator
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {}

    public final class Coordinator: NSObject, MTKViewDelegate {
        let captureController: ARKitCaptureController
        let renderer: MetalOverlayRenderer?

        init(captureController: ARKitCaptureController) {
            self.captureController = captureController
            self.renderer = try? MetalOverlayRenderer(depthPixelFormat: .depth32Float)
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard let renderer else { return }
            MainActor.assumeIsolated {
                guard view.drawableSize.width > 0, view.drawableSize.height > 0,
                    let drawable = view.currentDrawable,
                    let rpd = view.currentRenderPassDescriptor,
                    let cmd = renderer.commandQueue.makeCommandBuffer()
                else {
                    return
                }
                let (pb, config, liveGeometry) = captureController.currentRenderSnapshot(
                    viewportSize: view.drawableSize, renderer: renderer)
                renderer.encodeFrame(into: rpd, commandBuffer: cmd, pixelBuffer: pb, config: config, liveGeometry: liveGeometry)
                cmd.present(drawable)
                cmd.commit()
            }
        }
    }
}
