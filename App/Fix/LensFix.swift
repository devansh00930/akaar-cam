import CoreVideo
import Foundation
import Metal

/// Must match FixUniforms in Shaders.txt
struct FixUniforms {
    var scale = SIMD2<Float>(1, 1)
    var spot: Float = 0
    var haze: Float = 0
    var crisp: Float = 0
    var noise: Float = 0.003
    var detail: Float = 1
    var squeeze: Float = 1
}

/// What repairs one frame: the spot map of the lens and the haze in the picture.
struct LensFix {
    var gain: MTLTexture?
    var veil: MTLTexture?
    var guide: MTLTexture?
    var dehaze: Float = 0        // the slider, 0...1. How much is really taken off depends on the picture.
    var uniforms = FixUniforms()

    /// Enhance for video. `flat` keeps the light of a log clip as it is and only adds detail.
    mutating func enhance(flat: Bool, iso: Float, isClean: Bool) {
        let grain = 0.0017 * (max(iso, 50) / 100).squareRoot() * (isClean ? 1 : 2)
        uniforms.noise = min(max(grain, 0.0012), 0.016)
        let calm = min(max(1.15 - uniforms.noise * 32, 0.4), 1)      // noisy pictures get less
        uniforms.crisp = (flat ? 0.75 : 0.9) * calm
        uniforms.detail = 1 + (flat ? 0.12 : 0.18) * calm
        uniforms.squeeze = flat ? 1 : 0.92
    }

    /// How large a picture is on the 4:3 picture the map was made with. Both share the same middle.
    /// `cut` is the part of the camera picture that is used, for RAW frames.
    static func scale(fieldOfView: Float, mapFieldOfView: Float, zoom: Float, aspect: Float,
                      cut: Float = 1) -> SIMD2<Float> {
        var width: Float = 1
        if fieldOfView > 1, mapFieldOfView > 1 {
            width = tan(fieldOfView * .pi / 360) / tan(mapFieldOfView * .pi / 360)
        }
        width *= cut / max(zoom, 1)
        // `aspect` is height divided by width of the picture, the map has 3:4.
        return SIMD2(width, width * aspect / 0.75)
    }
}

/// The part of the light that is taken off as haze. Real black things give back about 3% of the light around them,
/// so only what is above that is haze. A clear picture loses nothing, and its shadows stay open.
func hazePart(slider: Float, dark: Float, mean: Float, isStrong: Bool = false) -> Float {
    guard slider > 0, mean > 0.0001 else { return 0 }
    let measured = max(dark / mean - 0.03, 0) * (isStrong ? 2.5 : 1.8) * min(slider / 0.25, 1)
    return min(measured, isStrong ? 0.24 : 0.16) + max(slider - 0.25, 0) * 0.16
}

/// Finds out how hazy the video is: how bright its darkest parts are. Call on one serial queue.
final class HazeMeter {
    private var frames = 0
    private var value: Float?

    func reset() {
        frames = 0
        value = nil
    }

    /// Changes slowly, so the picture does not pump.
    func part(_ source: FrameSource, slider: Float) -> Float {
        frames += 1
        if value == nil || frames % 12 == 0, let seen = measure(source) {
            value = value.map { $0 + (seen - $0) * 0.15 } ?? seen
        }
        return hazePart(slider: slider, dark: value ?? 0.03, mean: 1)
    }

    /// The darkest part of the picture compared with its average.
    private func measure(_ source: FrameSource) -> Float? {
        let buffer: CVPixelBuffer, isWide: Bool
        switch source {
        case .video(let b, _): (buffer, isWide) = (b, true)
        case .normal(let b): (buffer, isWide) = (b, false)
        case .log: return nil
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        var light: [Float] = []
        light.reserveCapacity(48 * 27)
        for j in 0..<27 {
            for i in 0..<48 {
                let x = (2 * i + 1) * width / 96, y = (2 * j + 1) * height / 54
                var sum: Float = 0
                for dy in 0..<4 {
                    let line = base + min(y + dy, height - 1) * row
                    for dx in 0..<4 {
                        let at = min(x + dx, width - 1)
                        sum += isWide ? (Float(line.assumingMemoryBound(to: UInt16.self)[at] >> 6) - 64) / 876
                                      : Float(line.assumingMemoryBound(to: UInt8.self)[at]) / 255
                    }
                }
                light.append(isWide ? HazeMeter.scene(sum / 16) : PhotoPlan.light(min(max(sum / 16, 0), 1)))
            }
        }
        let mean = light.reduce(0, +) / Float(light.count)
        guard mean > 0.001 else { return nil }
        light.sort()
        return light[light.count / 200] / mean
    }

    /// HLG back to scene light
    static func scene(_ value: Float) -> Float {
        let v = max(value, 0)
        return (v <= 0.5 ? v * v / 3 : (exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12) * 3.774
    }
}

extension FrameProcessor {
    func gainTexture(_ map: SpotMap) -> MTLTexture? {
        guard map.gains.count == map.width * map.height * 3 else { return nil }
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = map.width
        descriptor.height = map.height
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var pixels: [Float16] = []
        pixels.reserveCapacity(map.width * map.height * 4)
        for i in 0..<(map.width * map.height) {
            pixels += [Float16(map.gains[i * 3]), Float16(map.gains[i * 3 + 1]), Float16(map.gains[i * 3 + 2]), 1]
        }
        texture.replace(region: MTLRegionMake2D(0, 0, map.width, map.height), mipmapLevel: 0,
                        withBytes: pixels, bytesPerRow: map.width * 8)
        return texture
    }
}

/// How the numbers in a picture are to be read, see lightAt in Shaders.txt
enum LightKind: UInt32 {
    case hlg = 0
    case normal = 1
    case normal601 = 2
    case log = 3
}

/// Measures the haze: a tiny, very soft picture of all light in the frame. Call on one serial queue.
final class VeilMaker {
    static let width = 64
    static let height = 36

    private struct Uniforms {
        var step = SIMD2<Float>(0, 0)
        var keep: Float = 0
        var last: Float = 0
    }

    private let processor: FrameProcessor
    private let start: MTLComputePipelineState
    private let spread: MTLComputePipelineState
    private var work: [MTLTexture] = []
    private var ring: [MTLTexture] = []
    private var next = 0
    private var frames = 0
    private var latest: MTLTexture?

    init(processor: FrameProcessor) throws {
        self.processor = processor
        start = try processor.computePipeline("veilStart")
        spread = try processor.computePipeline("veilSpread")
        func texture() -> MTLTexture? {
            let descriptor = MTLTextureDescriptor()
            descriptor.pixelFormat = .rgba16Float
            descriptor.width = VeilMaker.width
            descriptor.height = VeilMaker.height
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            return processor.device.makeTexture(descriptor: descriptor)
        }
        work = (0..<2).compactMap { _ in texture() }
        ring = (0..<4).compactMap { _ in texture() }
    }

    func reset() {
        latest = nil
        frames = 0
    }

    /// Haze changes slowly, so it is measured on every `every`th frame only.
    func veil(for source: FrameSource, every: Int) -> MTLTexture? {
        frames += 1
        if let latest, frames % max(every, 1) != 0 { return latest }
        guard work.count == 2, ring.count == 4, let commands = processor.commandQueue.makeCommandBuffer(),
              let input = processor.lightInput(source) else { return latest }
        next = (next + 1) % 4
        let out = ring[next]
        var kind = input.kind.rawValue
        var across = Uniforms(step: SIMD2(1 / Float(VeilMaker.width), 0))
        var down = Uniforms(step: SIMD2(0, 1 / Float(VeilMaker.height)), keep: latest == nil ? 0 : 0.75, last: 1)
        guard let first = commands.makeComputeCommandEncoder() else { return latest }
        first.setComputePipelineState(start)
        first.setTexture(input.first, index: 0)
        first.setTexture(input.second, index: 1)
        first.setTexture(work[0], index: 2)
        first.setBytes(&kind, length: 4, index: 0)
        processor.dispatch(first, start, width: VeilMaker.width, height: VeilMaker.height)
        first.endEncoding()
        guard let second = commands.makeComputeCommandEncoder() else { return latest }
        second.setComputePipelineState(spread)
        second.setTexture(work[0], index: 0)
        second.setTexture(work[0], index: 1)
        second.setTexture(work[1], index: 2)
        second.setBytes(&across, length: MemoryLayout<Uniforms>.stride, index: 0)
        processor.dispatch(second, spread, width: VeilMaker.width, height: VeilMaker.height)
        second.endEncoding()
        guard let third = commands.makeComputeCommandEncoder() else { return latest }
        third.setComputePipelineState(spread)
        third.setTexture(work[1], index: 0)
        third.setTexture(latest ?? work[1], index: 1)
        third.setTexture(out, index: 2)
        third.setBytes(&down, length: MemoryLayout<Uniforms>.stride, index: 0)
        processor.dispatch(third, spread, width: VeilMaker.width, height: VeilMaker.height)
        third.endEncoding()
        commands.addCompletedHandler { _ in withExtendedLifetime(input) {} }
        processor.commit(commands)
        latest = out
        return out
    }
}

/// Splits a frame into large areas and small ones, for Enhance. Call on one serial queue.
final class GuideMaker {
    static let width = 128
    static let height = 72

    private struct Uniforms {
        var step = SIMD2<Float>(0, 0)
        var keep: Float = 0
        var last: Float = 0
    }

    private let processor: FrameProcessor
    private let start: MTLComputePipelineState
    private let spread: MTLComputePipelineState
    private let solve: MTLComputePipelineState
    private let blank: MTLTexture
    private var work: [MTLTexture] = []
    private var ring: [MTLTexture] = []
    private var next = 0
    private var frames = 0
    private var latest: MTLTexture?

    init(processor: FrameProcessor) throws {
        self.processor = processor
        start = try processor.computePipeline("guideStart")
        spread = try processor.computePipeline("veilSpread")
        solve = try processor.computePipeline("guideSolve")
        func texture(_ width: Int, _ height: Int) -> MTLTexture? {
            let descriptor = MTLTextureDescriptor()
            descriptor.pixelFormat = .rgba16Float
            descriptor.width = width
            descriptor.height = height
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            return processor.device.makeTexture(descriptor: descriptor)
        }
        work = (0..<4).compactMap { _ in texture(GuideMaker.width, GuideMaker.height) }
        ring = (0..<4).compactMap { _ in texture(GuideMaker.width, GuideMaker.height) }
        guard work.count == 4, ring.count == 4, let blank = texture(1, 1) else { throw ProcessorError.noMetal }
        self.blank = blank
    }

    func reset() {
        latest = nil
        frames = 0
    }

    func guide(for source: FrameSource, fix: LensFix, every: Int) -> MTLTexture? {
        frames += 1
        if let latest, frames % max(every, 1) != 0 { return latest }
        guard let commands = processor.commandQueue.makeCommandBuffer(), let input = processor.lightInput(source) else { return latest }
        next = (next + 1) % ring.count
        let out = ring[next], width = GuideMaker.width, height = GuideMaker.height

        func pass(_ pipeline: MTLComputePipelineState, _ textures: [MTLTexture], _ setUp: (MTLComputeCommandEncoder) -> Void) -> Bool {
            guard let encoder = commands.makeComputeCommandEncoder() else { return false }
            encoder.setComputePipelineState(pipeline)
            for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
            setUp(encoder)
            processor.dispatch(encoder, pipeline, width: width, height: height)
            encoder.endEncoding()
            return true
        }
        func blur(_ from: MTLTexture, _ to: MTLTexture, _ step: SIMD2<Float>) -> Bool {
            var u = Uniforms(step: step)
            return pass(spread, [from, from, to]) { $0.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0) }
        }
        let across = SIMD2<Float>(1 / Float(width), 0), down = SIMD2<Float>(0, 1 / Float(height))
        var kind = input.kind.rawValue, uniforms = fix.uniforms
        let good = pass(start, [input.first, input.second, work[0], fix.gain ?? blank, fix.veil ?? blank]) {
            $0.setBytes(&kind, length: 4, index: 0)
            $0.setBytes(&uniforms, length: MemoryLayout<FixUniforms>.stride, index: 1)
        } && blur(work[0], work[1], across) && blur(work[1], work[2], down)
            && pass(solve, [work[2], work[3]]) { _ in }
            && blur(work[3], work[1], across) && blur(work[1], out, down)
        guard good else { return latest }
        commands.addCompletedHandler { _ in withExtendedLifetime((input, fix)) {} }
        processor.commit(commands)
        latest = out
        return out
    }
}

/// The textures of a frame, however it came from the camera.
struct LightInput {
    let first: MTLTexture
    let second: MTLTexture
    let kind: LightKind
    let keep: Any
}

extension FrameProcessor {
    func lightInput(_ source: FrameSource) -> LightInput? {
        func planes(_ buffer: CVPixelBuffer, eightBit: Bool) -> LightInput? {
            guard let a = inputPlane(0, of: buffer, eightBit: eightBit), let b = inputPlane(1, of: buffer, eightBit: eightBit),
                  let y = CVMetalTextureGetTexture(a), let c = CVMetalTextureGetTexture(b) else { return nil }
            let kind: LightKind = !eightBit ? .hlg : FrameProcessor.usesBT601(buffer) ? .normal601 : .normal
            return LightInput(first: y, second: c, kind: kind, keep: (buffer, a, b))
        }
        switch source {
        case .video(_, let clean?): return LightInput(first: clean.y, second: clean.c, kind: .hlg, keep: clean)
        case .video(let buffer, nil): return planes(buffer, eightBit: false)
        case .normal(let buffer): return planes(buffer, eightBit: true)
        case .log(let texture): return LightInput(first: texture, second: texture, kind: .log, keep: texture)
        }
    }
}

/// Adds up frames of a plain wall in two halves. Call on one serial queue.
final class WallMeter {
    struct Sums {
        let first: [SIMD3<Float>]
        let second: [SIMD3<Float>]
        let clipped: Float
    }

    static let frames = 90

    private let processor: FrameProcessor
    private let pipeline: MTLComputePipelineState
    private var buffers: [MTLBuffer] = []
    private var count = 0
    private var done: ((Sums?) -> Void)?

    init(processor: FrameProcessor) throws {
        self.processor = processor
        pipeline = try processor.computePipeline("sumFrame")
    }

    var isRunning: Bool { done != nil }
    var progress: Double { Double(count) / Double(WallMeter.frames) }

    func begin(_ completion: @escaping (Sums?) -> Void) {
        let length = SpotFinder.width * SpotFinder.height * MemoryLayout<SIMD4<Float>>.stride
        buffers = (0..<2).compactMap { _ in processor.device.makeBuffer(length: length, options: .storageModeShared) }
        guard buffers.count == 2 else { return completion(nil) }
        for buffer in buffers { memset(buffer.contents(), 0, length) }
        count = 0
        done = completion
    }

    func cancel() { done = nil }

    func add(_ source: FrameSource) {
        guard let done, let input = processor.lightInput(source), let commands = processor.commandQueue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return }
        var grid = SIMD2<UInt32>(UInt32(SpotFinder.width), UInt32(SpotFinder.height))
        var kind = input.kind.rawValue
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(input.first, index: 0)
        encoder.setTexture(input.second, index: 1)
        // First half and second half in time: a mark on a moving wall is at different places in them.
        encoder.setBuffer(buffers[count < WallMeter.frames / 2 ? 0 : 1], offset: 0, index: 0)
        encoder.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
        encoder.setBytes(&kind, length: 4, index: 2)
        processor.dispatch(encoder, pipeline, width: SpotFinder.width, height: SpotFinder.height)
        encoder.endEncoding()
        count += 1
        let isLast = count == WallMeter.frames, buffers = self.buffers
        if isLast { self.done = nil }
        commands.addCompletedHandler { _ in
            withExtendedLifetime(input) {}
            guard isLast else { return }
            let half = Float(WallMeter.frames / 2), size = SpotFinder.width * SpotFinder.height
            var clipped: Float = 0
            let halves = buffers.map { buffer -> [SIMD3<Float>] in
                let points = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: size)
                return (0..<size).map { i in
                    clipped += points[i].w / half / Float(size) / 2
                    return SIMD3(points[i].x, points[i].y, points[i].z) / half
                }
            }
            done(Sums(first: halves[0], second: halves[1], clipped: clipped))
        }
        processor.commit(commands)
    }
}

/// Saved spot maps, one file for each lens.
enum SpotStore {
    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LensMaps", isDirectory: true)
    }

    private static func file(_ name: String) -> URL { folder.appendingPathComponent("\(name).plist") }

    static func load(_ name: String) -> SpotMap? {
        guard let data = try? Data(contentsOf: file(name)),
              let map = try? PropertyListDecoder().decode(SpotMap.self, from: data),
              map.gains.count == map.width * map.height * 3 else { return nil }
        return map
    }

    static func save(_ map: SpotMap, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(map).write(to: file(name), options: .atomic)
    }

    static func remove(_ name: String) { try? FileManager.default.removeItem(at: file(name)) }
}
