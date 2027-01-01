import AVKit
import CoreGraphics
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

/// Live camera picture with the log curve or LUT applied.
struct PreviewView: UIViewRepresentable {
    let engine: CameraEngine
    /// Where the finger was, and whether it was a long press.
    let onTouch: (CGPoint, Bool) -> Void

    func makeCoordinator() -> Renderer { Renderer(engine: engine) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: engine.processor?.device)
        view.colorPixelFormat = FrameProcessor.previewPixelFormat
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 60
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // Same colour space as the recorded file, so preview and clip match.
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        view.delegate = context.coordinator
        context.coordinator.onTouch = onTouch
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Renderer.tapped))
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Renderer.held))
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Renderer.pinched))
        [tap, hold, pinch].forEach(view.addGestureRecognizer)
        // Volume buttons work like the big button.
        if #available(iOS 17.2, *) {
            let engine = self.engine
            view.addInteraction(AVCaptureEventInteraction { event in
                if event.phase == .ended { engine.shutterPressed() }
            })
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) { context.coordinator.onTouch = onTouch }

    final class Renderer: NSObject, MTKViewDelegate {
        private let engine: CameraEngine
        var onTouch: ((CGPoint, Bool) -> Void)?
        private var startZoom: CGFloat = 1
        private var shown = -1
        private var shownAt = Date.distantPast

        init(engine: CameraEngine) {
            self.engine = engine
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            onTouch?(gesture.location(in: gesture.view), false)
        }

        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { onTouch?(gesture.location(in: gesture.view), true) }
        }

        @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { startZoom = engine.zoom }
            if gesture.state == .changed { engine.setZoomLevel(startZoom * gesture.scale) }
        }

        /// While the phone is hot or late, the preview draws fewer and smaller frames. The recording keeps its size.
        private func adapt(_ view: MTKView) {
            let strained = engine.isStrained
            let rate = strained ? 30 : 60, scale = strained ? UIScreen.main.scale / 2 : UIScreen.main.scale
            if view.preferredFramesPerSecond != rate { view.preferredFramesPerSecond = rate }
            if view.contentScaleFactor != scale { view.contentScaleFactor = scale }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            adapt(view)
            // Looks for a new camera frame 60 times a second, so each one is on the screen at once. The same frame is not drawn twice.
            let number = engine.frameNumber
            guard number != shown || Date().timeIntervalSince(shownAt) > 0.2 else { return }
            shown = number
            shownAt = Date()
            guard let processor = engine.processor,
                  let frame = engine.latestFrame(),
                  let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable else { return }
            processor.preview(input: frame.source, backdrop: frame.backdrop, fix: frame.fix, look: frame.look, aids: frame.aids,
                              pass: pass, drawable: drawable)
        }
    }
}
