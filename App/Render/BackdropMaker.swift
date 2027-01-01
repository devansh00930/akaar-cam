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
    private let shrink: MTLComputePipelineState

    private var ring: [MTLTexture] = []
    private var work: [MTLTexture] = []
    private var next = 0
    private var fade: Float = 0

    // The search runs next to the camera and never holds it up. The newest result is used.
    private let person = PersonMask()                                                      // searchQueue
    private let searchQueue = DispatchQueue(label: "akaar.person", qos: .userInitiated)
    private var small: CVPixelBuffer?
    private let lock = NSLock()
    private var searching = false
    private var searchedAt = Date.distantPast
    private var session = 0
    private var latest: (mask: MTLTexture, turn: Int, hasPerson: Bool)?

    init(processor: FrameProcessor) throws {
        self.processor = processor
        start = try processor.computePipeline("backdropStart")
        spread = try processor.computePipeline("backdropSpread")
        polish = try processor.computePipeline("backdropPolish")
        shrink = try processor.computePipeline("personInput")
    }

    func reset() {
        fade = 0
        lock.lock()
        session += 1
        latest = nil
        lock.unlock()
    }

    /// `amount` 0...1
    func make(from buffer: CVPixelBuffer, clean: CleanPlanes?, eightBit: Bool, amount: Float, angle: Int,
              fix: LensFix = LensFix()) -> Backdrop? {
        var held: [CVMetalTexture] = []
        var y = clean?.y, c = clean?.c
        if clean == nil {
            for index in 0..<2 {
                guard let plane = processor.inputPlane(index, of: buffer, eightBit: eightBit) else { return nil }
                held.append(plane)
                if index == 0 { y = CVMetalTextureGetTexture(plane) } else { c = CVMetalTextureGetTexture(plane) }
            }
        }
        if let y, let c { search(y, c, keep: (buffer, held), eightBit: eightBit, angle: angle) }
        lock.lock()
        let found = latest
        lock.unlock()
        fade += ((found?.hasPerson == true ? 1 : 0) - fade) * 0.25
        let mask = found?.mask, turn = found?.turn ?? 0
        guard let mask, fade > 0.02 else { return nil }

        let width = 480, height = 480 * CVPixelBufferGetHeight(buffer) / max(CVPixelBufferGetWidth(buffer), 1)
        if ring.first?.height != height {
            ring = (0..<4).compactMap { _ in texture(width, height) }
            work = (0..<2).compactMap { _ in texture(width, height) }
        }
        guard ring.count == 4, work.count == 2, let commands = processor.commandQueue.makeCommandBuffer() else { return nil }
        next = (next + 1) % 4
        let out = ring[next]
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
            // The blurred background gets the same lens fix as the sharp person.
            encoder.setTexture(fix.gain ?? mask, index: 4)
            encoder.setTexture(fix.veil ?? mask, index: 5)
            var f = fix.uniforms
            encoder.setBytes(&f, length: MemoryLayout<FixUniforms>.stride, index: 1)
            processor.dispatch(encoder, pipeline, width: width, height: height)
            encoder.endEncoding()
        }
        commands.addCompletedHandler { _ in withExtendedLifetime((buffer, held, fix)) {} }
        processor.commit(commands)
        return Backdrop(picture: out, mask: mask, turn: turn, strength: fade * min(1, amount * 6))
    }

    /// Starts a new search when the last one is done.
    private func search(_ y: MTLTexture, _ c: MTLTexture, keep: Any, eightBit: Bool, angle: Int) {
        lock.lock()
        let busy = searching || Date().timeIntervalSince(searchedAt) < 0.08      // enough for a person, and the phone stays cool
        if !busy {
            searching = true
            searchedAt = Date()
        }
        let started = session
        lock.unlock()
        guard !busy else { return }
        let height = 640 * y.height / max(y.width, 1) / 2 * 2
        if small == nil || CVPixelBufferGetHeight(small!) != height {
            small = nil
            CVPixelBufferCreate(nil, 640, height, kCVPixelFormatType_32BGRA, [
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ] as CFDictionary, &small)
        }
        guard let small, let target = processor.outputPicture(small), let output = CVMetalTextureGetTexture(target),
              let commands = processor.commandQueue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return endSearch() }
        var flag: UInt32 = eightBit ? 1 : 0
        encoder.setComputePipelineState(shrink)
        encoder.setTexture(y, index: 0)
        encoder.setTexture(c, index: 1)
        encoder.setTexture(output, index: 3)
        encoder.setBytes(&flag, length: 4, index: 0)
        processor.dispatch(encoder, shrink, width: 640, height: height)
        encoder.endEncoding()
        commands.addCompletedHandler { [weak self] _ in
            withExtendedLifetime((keep, target)) {}
            guard let self else { return }
            self.searchQueue.async {
                if let found = self.person.find(in: small, angle: angle) { self.store(found, session: started) }
                self.endSearch()
            }
        }
        processor.commit(commands)
    }

    private func endSearch() {
        lock.lock()
        searching = false
        lock.unlock()
    }

    private func store(_ found: PersonMask.Result, session started: Int) {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .r8Unorm
        descriptor.width = found.width
        descriptor.height = found.height
        descriptor.usage = .shaderRead
        guard let texture = processor.device.makeTexture(descriptor: descriptor) else { return }
        texture.replace(region: MTLRegionMake2D(0, 0, found.width, found.height), mipmapLevel: 0,
                        withBytes: found.bytes, bytesPerRow: found.width)
        lock.lock()
        if started == session { latest = (texture, found.turn, found.coverage > 0.012) }
        lock.unlock()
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
