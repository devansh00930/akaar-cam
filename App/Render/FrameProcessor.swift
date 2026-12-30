import CoreVideo
import Foundation
import Metal

/// Must match FrameUniforms in Shaders.txt
struct FrameUniforms {
    var useLUT: Float = 0
    var strength: Float = 1
    var lutSize: Float = 2
    var mirror: Float = 0
    var zebra: Float = 0
    var peaking: Float = 0
    var bt601: Float = 0
    var plain: Float = 0
    var sharpen: Float = 0
    var vignette: Float = 0
    var blur: Float = 0
    var maskTurn: Float = 0
}

/// A picture on its way through the app.
enum FrameSource {
    case video(CVPixelBuffer, CleanPlanes?)   // 10-bit HLG from the camera, and the same without noise
    case log(MTLTexture)        // developed RAW, already in log
    case normal(CVPixelBuffer)  // 8-bit picture: photo and slow motion
}

/// Drawn over the preview only, never recorded.
struct PreviewAids {
    var mirror = false
    var zebra: Float = 0
    var peaking = false
    var plain = false           // photo mode: no LUT means the normal picture
}

/// What the GPU should do to a frame.
struct LookState {
    var lut: MTLTexture?
    var strength: Float = 1
    var sharpen: Float = 0
    var vignette: Float = 0
    var blur: Float = 0         // background blur, needs a Backdrop
}

enum ProcessorError: LocalizedError {
    case noMetal
    case missingShaders

    var errorDescription: String? {
        switch self {
        case .noMetal: return "This device does not support Metal."
        case .missingShaders: return "Shader file is missing from the app."
        }
    }
}

/// Runs the log curve and the LUT on the GPU, for the preview and for recording.
final class FrameProcessor {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let library: MTLLibrary

    private let recordPipeline: MTLComputePipelineState
    private let recordLogPipeline: MTLComputePipelineState
    private let recordNormalPipeline: MTLComputePipelineState
    private let developPipeline: MTLComputePipelineState
    private let shrinkPipeline: MTLComputePipelineState
    private let previewPipeline: MTLRenderPipelineState
    private let previewLogPipeline: MTLRenderPipelineState
    private let previewNormalPipeline: MTLRenderPipelineState
    private let blankLUT: MTLTexture
    private let blankPicture: MTLTexture
    private let previewCache: CVMetalTextureCache
    private let inputCache: CVMetalTextureCache
    private let outputCache: CVMetalTextureCache

    private let countLock = NSLock()
    private var waiting = 0

    /// GPU jobs that are not finished yet.
    var unfinished: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return waiting
    }

    /// The GPU is about three frames behind (a frame is up to five jobs, plus the preview): extras like
    /// noise reduction are skipped until it has caught up.
    var isBehind: Bool { unfinished > 15 }

    func commit(_ commands: MTLCommandBuffer) {
        countLock.lock()
        waiting += 1
        countLock.unlock()
        commands.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            self.countLock.lock()
            self.waiting -= 1
            self.countLock.unlock()
        }
        commands.commit()
    }

    static let previewPixelFormat: MTLPixelFormat = .bgra8Unorm

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw ProcessorError.noMetal }
        self.device = device
        self.commandQueue = queue

        guard let url = Bundle.main.url(forResource: "Shaders", withExtension: "txt") else {
            throw ProcessorError.missingShaders
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        self.library = library
        func compute(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw ProcessorError.missingShaders }
            return try device.makeComputePipelineState(function: function)
        }
        func render(_ name: String) throws -> MTLRenderPipelineState {
            guard let vertex = library.makeFunction(name: "previewVertex"),
                  let fragment = library.makeFunction(name: name) else { throw ProcessorError.missingShaders }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = FrameProcessor.previewPixelFormat
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        recordPipeline = try compute("recordFrame")
        recordLogPipeline = try compute("recordLog")
        recordNormalPipeline = try compute("recordNormal")
        developPipeline = try compute("developRaw")
        shrinkPipeline = try compute("shrinkLog")
        previewPipeline = try render("previewFragment")
        previewLogPipeline = try render("previewLogFragment")
        previewNormalPipeline = try render("previewNormalFragment")

        let blank = MTLTextureDescriptor()
        blank.textureType = .type3D
        blank.pixelFormat = .rgb10a2Unorm
        blank.width = 2
        blank.height = 2
        blank.depth = 2
        blank.usage = .shaderRead
        let dot = MTLTextureDescriptor()
        dot.pixelFormat = .r8Unorm
        dot.width = 1
        dot.height = 1
        dot.usage = .shaderRead
        guard let blankTexture = device.makeTexture(descriptor: blank),
              let dotTexture = device.makeTexture(descriptor: dot),
              let c1 = FrameProcessor.makeCache(device, writable: false),
              let c2 = FrameProcessor.makeCache(device, writable: false),
              let c3 = FrameProcessor.makeCache(device, writable: true) else {
            throw ProcessorError.noMetal
        }
        blankLUT = blankTexture
        blankPicture = dotTexture
        previewCache = c1
        inputCache = c2
        outputCache = c3
    }

    func computePipeline(_ name: String) throws -> MTLComputePipelineState {
        guard let function = library.makeFunction(name: name) else { throw ProcessorError.missingShaders }
        return try device.makeComputePipelineState(function: function)
    }

    func inputPlane(_ index: Int, of buffer: CVPixelBuffer, eightBit: Bool = false) -> CVMetalTexture? {
        plane(index, of: buffer, cache: inputCache, eightBit: eightBit)
    }

    /// A texture that writes into a BGRA picture.
    func outputPicture(_ buffer: CVPixelBuffer) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, outputCache, buffer, nil, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &texture)
        return texture
    }

    private static func makeCache(_ device: MTLDevice, writable: Bool) -> CVMetalTextureCache? {
        var usage: MTLTextureUsage = [.shaderRead]
        if writable { usage.insert(.shaderWrite) }
        let attributes: [String: Any] = [
            kCVMetalTextureUsage as String: NSNumber(value: usage.rawValue)
        ]
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, attributes as CFDictionary, &cache)
        return cache
    }

    private func plane(_ index: Int, of buffer: CVPixelBuffer, cache: CVMetalTextureCache, eightBit: Bool = false) -> CVMetalTexture? {
        let format: MTLPixelFormat = eightBit ? (index == 0 ? .r8Unorm : .rg8Unorm) : (index == 0 ? .r16Unorm : .rg16Unorm)
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, nil,
            format,
            CVPixelBufferGetWidthOfPlane(buffer, index),
            CVPixelBufferGetHeightOfPlane(buffer, index),
            index, &texture)
        return texture
    }

    private func uniforms(for look: LookState, backdrop: Backdrop?, aids: PreviewAids = PreviewAids()) -> FrameUniforms {
        var u = FrameUniforms()
        u.useLUT = look.lut == nil ? 0 : 1
        u.strength = look.strength
        u.lutSize = Float(look.lut?.width ?? 2)
        u.mirror = aids.mirror ? 1 : 0
        u.zebra = aids.zebra
        u.peaking = aids.peaking ? 1 : 0
        u.plain = aids.plain ? 1 : 0
        u.sharpen = look.sharpen
        u.vignette = look.vignette
        if look.blur > 0, let backdrop {
            u.blur = backdrop.strength
            u.maskTurn = Float(backdrop.turn)
        }
        return u
    }

    static func usesP3(_ buffer: CVPixelBuffer) -> Bool {
        guard let primaries = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) else { return false }
        return CFEqual(primaries, kCVImageBufferColorPrimaries_P3_D65)
    }

    static func usesBT601(_ buffer: CVPixelBuffer) -> Bool {
        guard let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) else { return false }
        return CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
    }

    func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    /// Converts one frame into `output`. `completion` runs when the GPU is done.
    func record(input: FrameSource, backdrop: Backdrop?, fix: LensFix, output: CVPixelBuffer, look: LookState,
                completion: @escaping (Bool) -> Void) {
        guard let yOut = plane(0, of: output, cache: outputCache),
              let cOut = plane(1, of: output, cache: outputCache),
              let cOutTexture = CVMetalTextureGetTexture(cOut),
              let commands = commandQueue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else {
            completion(false)
            return
        }
        var u = uniforms(for: look, backdrop: backdrop)
        var inputs: [CVMetalTexture] = []
        let pipeline: MTLComputePipelineState
        switch input {
        case .video(_, let clean?):
            pipeline = recordPipeline
            encoder.setTexture(clean.y, index: 0)
            encoder.setTexture(clean.c, index: 1)
        case .video(let buffer, nil):
            pipeline = recordPipeline
            for index in 0..<2 {
                guard let texture = plane(index, of: buffer, cache: inputCache) else { continue }
                inputs.append(texture)
                encoder.setTexture(CVMetalTextureGetTexture(texture), index: index)
            }
        case .log(let texture):
            pipeline = recordLogPipeline
            encoder.setTexture(texture, index: 0)
        case .normal(let buffer):
            pipeline = recordNormalPipeline
            u.bt601 = (FrameProcessor.usesBT601(buffer) ? 1 : 0) + (FrameProcessor.usesP3(buffer) ? 2 : 0)
            for index in 0..<2 {
                guard let texture = plane(index, of: buffer, cache: inputCache, eightBit: true) else { continue }
                inputs.append(texture)
                encoder.setTexture(CVMetalTextureGetTexture(texture), index: index)
            }
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(CVMetalTextureGetTexture(yOut), index: 2)
        encoder.setTexture(cOutTexture, index: 3)
        encoder.setTexture(look.lut ?? blankLUT, index: 4)
        encoder.setTexture(backdrop?.picture ?? blankPicture, index: 5)
        encoder.setTexture(backdrop?.mask ?? blankPicture, index: 6)
        encoder.setTexture(fix.gain ?? blankPicture, index: 7)
        encoder.setTexture(fix.veil ?? blankPicture, index: 8)
        encoder.setTexture(fix.guide ?? blankPicture, index: 9)
        encoder.setBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        var f = fix.uniforms
        encoder.setBytes(&f, length: MemoryLayout<FixUniforms>.stride, index: 1)
        dispatch(encoder, pipeline, width: cOutTexture.width, height: cOutTexture.height)
        encoder.endEncoding()

        // With clean planes the camera buffer is not needed any more. Giving it back early keeps the camera running.
        var held: Any = input
        if case .video(_, let clean?) = input { held = clean }
        commands.addCompletedHandler { [inputs, held] buffer in
            // Keep the buffers and their textures alive until the GPU is done.
            withExtendedLifetime((held, output, inputs, yOut, cOut, backdrop, fix)) {
                completion(buffer.status == .completed)
            }
        }
        commit(commands)
    }

    /// Sensor data -> log picture.
    func develop(raw: CVPixelBuffer, uniforms: RawUniforms, into output: MTLTexture) -> Bool {
        var source: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, inputCache, raw, nil, .r16Uint,
                                                  CVPixelBufferGetWidth(raw), CVPixelBufferGetHeight(raw), 0, &source)
        guard let texture = source.flatMap({ CVMetalTextureGetTexture($0) }) ?? copyRaw(raw),
              let commands = commandQueue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return false }
        var u = uniforms
        encoder.setComputePipelineState(developPipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBytes(&u, length: MemoryLayout<RawUniforms>.stride, index: 0)
        dispatch(encoder, developPipeline, width: output.width, height: output.height)
        encoder.endEncoding()
        commands.addCompletedHandler { [source] _ in
            withExtendedLifetime((raw, source, texture)) {}
        }
        commit(commands)
        return true
    }

    /// For RAW buffers that the GPU cannot read directly.
    private func copyRaw(_ raw: CVPixelBuffer) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(raw), height = CVPixelBufferGetHeight(raw)
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .r16Uint
        descriptor.width = width
        descriptor.height = height
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor),
              CVPixelBufferLockBaseAddress(raw, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(raw, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(raw) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: base, bytesPerRow: CVPixelBufferGetBytesPerRow(raw))
        return texture
    }

    /// Reads back a small portrait square of a log picture.
    func shrink(_ texture: MTLTexture, side: Int, completion: @escaping ([SIMD4<Float>]) -> Void) {
        let count = side * side
        guard let buffer = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let commands = commandQueue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return }
        var points = UInt32(side)
        encoder.setComputePipelineState(shrinkPipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&points, length: MemoryLayout<UInt32>.size, index: 1)
        dispatch(encoder, shrinkPipeline, width: side, height: side)
        encoder.endEncoding()
        commands.addCompletedHandler { _ in
            let pointer = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
            completion(Array(UnsafeBufferPointer(start: pointer, count: count)))
        }
        commit(commands)
    }

    /// Draws a frame to the screen.
    func preview(input: FrameSource, backdrop: Backdrop?, fix: LensFix, look: LookState, aids: PreviewAids,
                 pass: MTLRenderPassDescriptor, drawable: MTLDrawable) {
        guard unfinished < 18, let commands = commandQueue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = uniforms(for: look, backdrop: backdrop, aids: aids)
        var inputs: [CVMetalTexture] = []
        switch input {
        case .video(_, let clean?):
            encoder.setRenderPipelineState(previewPipeline)
            encoder.setFragmentTexture(clean.y, index: 0)
            encoder.setFragmentTexture(clean.c, index: 1)
        case .video(let buffer, nil):
            encoder.setRenderPipelineState(previewPipeline)
            for index in 0..<2 {
                guard let texture = plane(index, of: buffer, cache: previewCache) else { continue }
                inputs.append(texture)
                encoder.setFragmentTexture(CVMetalTextureGetTexture(texture), index: index)
            }
        case .log(let texture):
            encoder.setRenderPipelineState(previewLogPipeline)
            encoder.setFragmentTexture(texture, index: 0)
        case .normal(let buffer):
            encoder.setRenderPipelineState(previewNormalPipeline)
            u.bt601 = (FrameProcessor.usesBT601(buffer) ? 1 : 0) + (FrameProcessor.usesP3(buffer) ? 2 : 0)
            for index in 0..<2 {
                guard let texture = plane(index, of: buffer, cache: previewCache, eightBit: true) else { continue }
                inputs.append(texture)
                encoder.setFragmentTexture(CVMetalTextureGetTexture(texture), index: index)
            }
        }
        encoder.setFragmentTexture(look.lut ?? blankLUT, index: 2)
        encoder.setFragmentTexture(backdrop?.picture ?? blankPicture, index: 3)
        encoder.setFragmentTexture(backdrop?.mask ?? blankPicture, index: 4)
        encoder.setFragmentTexture(fix.gain ?? blankPicture, index: 5)
        encoder.setFragmentTexture(fix.veil ?? blankPicture, index: 6)
        encoder.setFragmentTexture(fix.guide ?? blankPicture, index: 7)
        encoder.setFragmentBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        var f = fix.uniforms
        encoder.setFragmentBytes(&f, length: MemoryLayout<FixUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commands.addCompletedHandler { [inputs] _ in
            withExtendedLifetime((input, inputs, backdrop, fix)) {}
        }
        commands.present(drawable)
        commit(commands)
    }
}
