import AVKit
import CoreGraphics
import MetalKit
import QuartzCore
import SwiftUI

/// Live camera picture with the log curve or LUT applied.
struct PreviewView: UIViewRepresentable {
    let engine: CameraEngine

    func makeCoordinator() -> Renderer { Renderer(engine: engine) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: engine.processor?.device)
        view.colorPixelFormat = FrameProcessor.previewPixelFormat
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 30
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // Same colour space as the recorded file, so preview and clip match.
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        view.delegate = context.coordinator
        // Volume buttons work like the big button.
        if #available(iOS 17.2, *) {
            let engine = self.engine
            view.addInteraction(AVCaptureEventInteraction { event in
                if event.phase == .ended { engine.shutterPressed() }
            })
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}

    final class Renderer: NSObject, MTKViewDelegate {
        private let engine: CameraEngine

        init(engine: CameraEngine) {
            self.engine = engine
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let processor = engine.processor,
                  let frame = engine.latestFrame(),
                  let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable else { return }
            processor.preview(input: frame.source, look: frame.look, aids: frame.aids,
                              pass: pass, drawable: drawable)
        }
    }
}
