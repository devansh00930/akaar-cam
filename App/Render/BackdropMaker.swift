import CoreVideo
import Foundation
import Metal

/// A blurred copy of the background and where the person is.
struct Backdrop {
    let picture: MTLTexture
    let mask: MTLTexture
    let turn: Int
    let strength: Float
}

/// Must match BackdropUniforms in Shaders.txt
struct BackdropUniforms {
    var radius: Float = 0
    var turn: Float = 0
    var normal: Float = 0
    var bt601: Float = 0
}

/// Blurs what is behind a person, frame by frame. Call everything on the same serial queue.
final class BackdropMaker {
    private let processor: FrameProcessor
    private let start: MTLComputePipelineState
    private let spread: MTLComputePipelineState
    private let polish: MTLComputePipelineState
    private let person = PersonMask()

    private var ring: [MTLTexture] = []
    private var work: [MTLTexture] = []
    private var next = 0
    private var mask: MTLTexture?
    private var turn = 0
    private var hasPerson = false
    private var fade: Float = 0
    private var cost = 0.0          // seconds per search, smoothed
    private var frames = 0

    init(processor: FrameProcessor) throws {
        self.processor = processor
        start = try processor.computePipeline("backdropStart")
        spread = try processor.computePipeline("backdropSpread")
        polish = try processor.computePipeline("backdropPolish")
    }

    func reset() {
        mask = nil
        fade = 0
        frames = 0
        person.reset()
    }

    /// `amount` 0...1, `rate` is frames per second.
    func make(from buffer: CVPixelBuffer, clean: CleanPlanes?, eightBit: Bool, amount: Float, angle: Int, rate: Int) -> Backdrop? {
        findPerson(in: buffer, angle: angle, rate: rate)
        fade += ((hasPerson ? 1 : 0) - fade) * 0.25
        guard let mask, fade > 0.02 else { return nil }

        let width = 480, height = 480 * CVPixelBufferGetHeight(buffer) / max(CVPixelBufferGetWidth(buffer), 1)
        if ring.first?.height != height {
            ring = (0..<4).compactMap { _ in texture(width, height) }
            work = (0..<2).compactMap { _ in texture(width, height) }
        }
        guard ring.count == 4, work.count == 2, let commands = processor.commandQueue.makeCommandBuffer() else { return nil }
        next = (next + 1) % 4
        let out = ring[next]
        var held: [CVMetalTexture] = []
        var y = clean?.y, c = clean?.c
        if clean == nil {
            for index in 0..<2 {
                guard let plane = processor.inputPlane(index, of: buffer, eightBit: eightBit) else { return nil }
                held.append(plane)
                if index == 0 { y = CVMetalTextureGetTexture(plane) } else { c = CVMetalTextureGetTexture(plane) }
            }
        }
        var u = BackdropUniforms()
        u.radius = 2 + 14 * amount
        u.turn = Float(turn)
        u.normal = eightBit ? 1 : 0
        u.bt601 = eightBit && FrameProcessor.usesBT601(buffer) ? 1 : 0
        let steps: [(MTLComputePipelineState, [MTLTexture?])] = [
            (start, [y, c, mask, work[0]]), (spread, [work[0], nil, nil, work[1]]), (polish, [work[1], nil, nil, out])
        ]
        for (pipeline, textures) in steps {
            guard let encoder = commands.makeComputeCommandEncoder() else { return nil }
            encoder.setComputePipelineState(pipeline)
            for (index, item) in textures.enumerated() where item != nil { encoder.setTexture(item, index: index) }
            encoder.setBytes(&u, length: MemoryLayout<BackdropUniforms>.stride, index: 0)
            processor.dispatch(encoder, pipeline, width: width, height: height)
            encoder.endEncoding()
        }
        commands.addCompletedHandler { _ in withExtendedLifetime((buffer, held)) {} }
        commands.commit()
        return Backdrop(picture: out, mask: mask, turn: turn, strength: fade * min(1, amount * 6))
    }

    private func findPerson(in buffer: CVPixelBuffer, angle: Int, rate: Int) {
        frames += 1
        // When one search takes too long for this frame rate, only every second or third frame is searched.
        let every = max(1, Int((cost * Double(rate) / 0.7).rounded(.up)))
        guard mask == nil || frames % every == 0 else { return }
        let began = Date()
        let found = person.find(in: buffer, angle: angle)
        cost = cost * 0.8 + Date().timeIntervalSince(began) * 0.2
        guard let found else { return }
        hasPerson = found.coverage > 0.012
        turn = found.turn
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .r8Unorm
        descriptor.width = found.width
        descriptor.height = found.height
        descriptor.usage = .shaderRead
        guard let texture = processor.device.makeTexture(descriptor: descriptor) else { return }
        texture.replace(region: MTLRegionMake2D(0, 0, found.width, found.height), mipmapLevel: 0,
                        withBytes: found.bytes, bytesPerRow: found.width)
        mask = texture
    }

    private func texture(_ width: Int, _ height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = width
        descriptor.height = height
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return processor.device.makeTexture(descriptor: descriptor)
    }
}
