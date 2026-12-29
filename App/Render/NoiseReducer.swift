import CoreVideo
import Foundation
import Metal

/// Must match CalmUniforms in Shaders.txt
struct CalmUniforms {
    var noiseLow = SIMD4<Float>(repeating: 0.004)
    var noiseHigh = SIMD4<Float>(repeating: 0.004)
    var blend: Float = 0
    var smoothing: Float = 0
    var wide: Float = 0
    var unused: Float = 0
}

/// Brightness and colour planes after noise reduction, still HLG.
struct CleanPlanes {
    let y: MTLTexture
    let c: MTLTexture
}

/// Averages still areas over time and smooths moving areas a little.
/// It learns how strong the noise is from the picture itself, so a clean picture is left alone.
/// Call everything on the same serial queue.
final class NoiseReducer {
    private let processor: FrameProcessor
    private let calmFrame: MTLComputePipelineState
    private let calmLog: MTLComputePipelineState
    private let measure: MTLComputePipelineState

    private var planes: [CleanPlanes] = []
    private var pictures: [MTLTexture] = []
    private var next = 0
    private var frames = 0

    private let lock = NSLock()
    private var curve = NoiseReducer.startCurve
    private var learned = 0
    private var session = 0

    private static let startCurve = [Float](repeating: 0.004, count: 8)
    private static let columns = 64
    private static let rows = 36

    init(processor: FrameProcessor) throws {
        self.processor = processor
        calmFrame = try processor.computePipeline("calmFrame")
        calmLog = try processor.computePipeline("calmLog")
        measure = try processor.computePipeline("measureFrame")
    }

    /// Forgets the last frame. Call when the camera changes.
    func reset() {
        frames = 0
        planes = []
        pictures = []
        lock.lock()
        curve = NoiseReducer.startCurve
        learned = 0
        session += 1
        lock.unlock()
    }

    func clean(_ buffer: CVPixelBuffer) -> CleanPlanes? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if planes.first?.y.width != width || planes.first?.y.height != height {
            frames = 0
            planes = (0..<4).compactMap { _ in
                guard let y = makeTexture(.r16Unorm, width, height),
                      let c = makeTexture(.rg16Unorm, width / 2, height / 2) else { return nil }
                return CleanPlanes(y: y, c: c)
            }
        }
        guard planes.count == 4,
              let yIn = processor.inputPlane(0, of: buffer), let cIn = processor.inputPlane(1, of: buffer),
              let yTexture = CVMetalTextureGetTexture(yIn), let cTexture = CVMetalTextureGetTexture(cIn),
              let commands = processor.commandQueue.makeCommandBuffer() else { return nil }
        let old = planes[next]
        next = (next + 1) % 4
        let out = planes[next]
        learn(commands, now: yTexture, old: old.y, light: SIMD4(1, 0, 0, 0))
        guard let encoder = commands.makeComputeCommandEncoder() else { return nil }
        var u = uniforms()
        encoder.setComputePipelineState(calmFrame)
        encoder.setTexture(yTexture, index: 0)
        encoder.setTexture(cTexture, index: 1)
        encoder.setTexture(old.y, index: 2)
        encoder.setTexture(old.c, index: 3)
        encoder.setTexture(out.y, index: 4)
        encoder.setTexture(out.c, index: 5)
        encoder.setBytes(&u, length: MemoryLayout<CalmUniforms>.stride, index: 0)
        processor.dispatch(encoder, calmFrame, width: out.c.width, height: out.c.height)
        encoder.endEncoding()
        commands.addCompletedHandler { _ in
            // Keep the camera buffer alive until the GPU is done.
            withExtendedLifetime((buffer, yIn, cIn)) {}
        }
        processor.commit(commands)
        frames += 1
        return out
    }

    func clean(_ picture: MTLTexture) -> MTLTexture? {
        if pictures.first?.width != picture.width || pictures.first?.height != picture.height {
            frames = 0
            pictures = (0..<4).compactMap { _ in makeTexture(.rgba16Float, picture.width, picture.height) }
        }
        guard pictures.count == 4, let commands = processor.commandQueue.makeCommandBuffer() else { return nil }
        let old = pictures[next]
        next = (next + 1) % 4
        let out = pictures[next]
        learn(commands, now: picture, old: old, light: SIMD4(0.2126, 0.7152, 0.0722, 0))
        guard let encoder = commands.makeComputeCommandEncoder() else { return nil }
        var u = uniforms()
        encoder.setComputePipelineState(calmLog)
        encoder.setTexture(picture, index: 0)
        encoder.setTexture(old, index: 2)
        encoder.setTexture(out, index: 4)
        encoder.setBytes(&u, length: MemoryLayout<CalmUniforms>.stride, index: 0)
        processor.dispatch(encoder, calmLog, width: out.width / 2, height: out.height / 2)
        encoder.endEncoding()
        processor.commit(commands)
        frames += 1
        return out
    }

    private func makeTexture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = format
        descriptor.width = width
        descriptor.height = height
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return processor.device.makeTexture(descriptor: descriptor)
    }

    private func uniforms() -> CalmUniforms {
        lock.lock()
        defer { lock.unlock() }
        var u = CalmUniforms()
        u.noiseLow = SIMD4(curve[0], curve[1], curve[2], curve[3])
        u.noiseHigh = SIMD4(curve[4], curve[5], curve[6], curve[7])
        u.blend = frames == 0 ? 0 : 0.8
        u.smoothing = learned == 0 ? 0 : 0.9
        u.wide = 1
        return u
    }

    /// What was learned about the noise, for tests and reports.
    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return "\(learned) checks, " + curve.map { String(format: "%.4f", $0) }.joined(separator: " ")
    }

    // MARK: How strong is the noise

    private func learn(_ commands: MTLCommandBuffer, now: MTLTexture, old: MTLTexture, light: SIMD4<Float>) {
        guard frames > 0, frames < 5 || frames % 6 == 0 else { return }
        let columns = NoiseReducer.columns, rows = NoiseReducer.rows, count = columns * rows
        guard let buffer = processor.device.makeBuffer(length: count * MemoryLayout<SIMD2<Float>>.stride,
                                                       options: .storageModeShared),
              let encoder = commands.makeComputeCommandEncoder() else { return }
        var grid = SIMD2<UInt32>(UInt32(columns), UInt32(rows))
        var weights = light
        encoder.setComputePipelineState(measure)
        encoder.setTexture(now, index: 0)
        encoder.setTexture(old, index: 2)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
        encoder.setBytes(&weights, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
        processor.dispatch(encoder, measure, width: columns, height: rows)
        encoder.endEncoding()
        lock.lock()
        let started = session
        lock.unlock()
        commands.addCompletedHandler { [weak self] done in
            guard done.status == .completed else { return }
            let pointer = buffer.contents().bindMemory(to: SIMD2<Float>.self, capacity: count)
            self?.update(Array(UnsafeBufferPointer(start: pointer, count: count)), session: started)
        }
    }

    /// Most of the picture stands still or is plain, so the smaller differences are pure noise.
    private func update(_ points: [SIMD2<Float>], session started: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard started == session else { return }
        curve = NoiseReducer.nextCurve(curve, points: points, first: learned < 3)
        learned += 1
    }

    static func nextCurve(_ curve: [Float], points: [SIMD2<Float>], first: Bool) -> [Float] {
        var steps = [[Float]](repeating: [], count: 8)
        for point in points where point.x.isFinite && point.y.isFinite {
            steps[min(max(Int(point.x * 7 + 0.5), 0), 7)].append(point.y)
        }
        var result = curve
        for index in 0..<8 where steps[index].count >= 24 {
            let sorted = steps[index].sorted()
            let value = min(max(sorted[sorted.count * 15 / 100], 0.0006), 0.05)
            result[index] = first ? value : curve[index] * 0.7 + value * 0.3
        }
        // Brightness steps that are not in the picture follow the nearest one that is.
        for index in 0..<8 where steps[index].count < 24 {
            for distance in 1..<8 {
                let near = [index - distance, index + distance].filter { $0 >= 0 && $0 < 8 && steps[$0].count >= 24 }
                if near.isEmpty { continue }
                result[index] = near.map { result[$0] }.reduce(0, +) / Float(near.count)
                break
            }
        }
        return result
    }
}
