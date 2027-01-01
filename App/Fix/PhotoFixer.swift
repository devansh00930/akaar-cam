import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import Metal

/// Must match PhotoUniforms in Shaders.txt
struct PhotoUniforms {
    var size = SIMD2<Float>(1, 1)
    var scale = SIMD2<Float>(1, 1)
    var spot: Float = 0
    var haze: Float = 0
    var isLight: Float = 0
    var enhance: Float = 0
    var lift: Float = 0
    var squeeze: Float = 1
    var detail: Float = 1
    var sharpen: Float = 0
    var noise: Float = 0.05
    var black: Float = 0
    var vibrance: Float = 0
    var top: Float = 0
    var width: UInt32 = 0
    var rows: UInt32 = 0
    var skip: UInt32 = 0
    var reach: UInt32 = 1
    var grain: Float = 0
    var unused: Float = 0
}

/// What to do to a photo before a LUT touches it.
struct PhotoRepair {
    let fixer: PhotoFixer
    var fix = LensFix()
    var dehaze: Float = 0        // the slider
    var enhance = false
    /// A log photo keeps its flat light, Enhance only adds detail.
    var keepsLight = false
    /// The photo AI takes off more haze. It gives the light back afterwards.
    var isStrong = false

    var isActive: Bool { fix.uniforms.spot > 0 || dehaze > 0 || enhance }
}

/// Lens fix, dehaze and finishing for full-size photos. Works in strips, so 48 MP fits into memory.
final class PhotoFixer {
    private let processor: FrameProcessor
    private let pipeline: MTLComputePipelineState
    private let blank: MTLTexture
    private let context: CIContext
    /// iOS gives no graphics chip to an app that is closed. This way takes the processor instead, without Enhance.
    private let usesProcessor: Bool
    /// How much haze the last photo had. Only for a fixer that is used on one queue.
    private(set) var lastHaze: Float = 0
    private static let margin = 18      // 2 x the widest ring of finishPhoto
    private static let strip = 512

    init(processor: FrameProcessor, usesProcessor: Bool = false) throws {
        self.processor = processor
        self.usesProcessor = usesProcessor
        context = CIContext(options: [.useSoftwareRenderer: usesProcessor, .cacheIntermediates: false])
        pipeline = try processor.computePipeline("finishPhoto")
        guard let blank = PhotoFixer.texture(processor.device, .rgba16Float, 1, 1, [Float16](repeating: 1, count: 4), 8) else {
            throw ProcessorError.noMetal
        }
        self.blank = blank
    }

    /// `image` must not be rotated: the spots are fixed to the sensor. With `isLight` it is a RAW photo
    /// without any tone curve and comes back as flat log.
    func run(_ image: CIImage, repair: PhotoRepair, isLight: Bool) -> CGImage? {
        guard let output = CGColorSpace(name: isLight ? CGColorSpace.sRGB : CGColorSpace.displayP3),
              let input = CGColorSpace(name: isLight ? CGColorSpace.extendedLinearITUR_2020 : CGColorSpace.displayP3) else { return nil }
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 16, height > 16, width < 20_000, height < 20_000 else { return nil }

        var u = PhotoUniforms()
        u.size = SIMD2(Float(width), Float(height))
        u.scale = repair.fix.uniforms.scale
        u.spot = repair.fix.gain == nil ? 0 : repair.fix.uniforms.spot
        u.isLight = isLight ? 1 : 0
        u.enhance = repair.enhance ? 1 : 0
        u.reach = max(width, height) > 6000 ? 2 : 1

        lastHaze = 0
        // Everything that needs the whole picture is decided on a small copy.
        var veil = blank, guide = blank
        var hazeMap: [SIMD3<Float>] = [], hazeWidth = 1, hazeHeight = 1
        if repair.dehaze > 0 || u.enhance > 0 {
            guard var small = smallCopy(image, extent: extent, space: input, isLight: isLight) else { return nil }
            let seenBefore = small.light
            let levels = small.light.map { max(0.2126 * $0.x + 0.7152 * $0.y + 0.0722 * $0.z, 0) }.sorted()
            u.haze = hazePart(slider: repair.dehaze, dark: levels[levels.count / 200], mean: levels.reduce(0, +) / Float(levels.count), isStrong: repair.isStrong)
            lastHaze = u.haze
            if u.haze > 0 {
                let haze = PhotoPlan.veil(light: small.light, width: small.width, height: small.height)
                (hazeMap, hazeWidth, hazeHeight) = (haze, small.width, small.height)
                var pixels: [Float16] = []
                for v in haze { pixels += [Float16(v.x), Float16(v.y), Float16(v.z), 1] }
                veil = PhotoFixer.texture(processor.device, .rgba16Float, small.width, small.height, pixels, 8) ?? blank
                for i in small.light.indices {
                    let seen: SIMD3<Float> = pointwiseMax(small.light[i], .zero)
                    let all: SIMD3<Float> = seen + haze[i] * u.haze + 0.00001
                    small.light[i] = seen * seen / all / (1 - u.haze)
                }
            }
            if u.enhance > 0 {
                let plan = PhotoPlan(light: small.light, before: seenBefore, width: small.width, height: small.height)
                u.lift = plan.lift
                u.squeeze = plan.squeeze
                u.detail = plan.detail
                u.sharpen = plan.sharpen
                u.black = plan.black
                u.vibrance = plan.vibrance
                u.grain = max(width, height) > 3000 ? 1 : 0.6      // a small photo shows grain larger
                if isLight || repair.keepsLight {
                    u.grain = 0
                    u.lift = 0
                    u.squeeze = 1
                    u.black = 0
                    u.vibrance = 0
                }
                // ProRAW comes without any sharpening. iOS has already sharpened the others.
                if isLight { u.sharpen = 1.2 }
                u.noise = noise(of: image, extent: extent, space: input, isLight: isLight)
                // Noisy photos get less of both.
                let calm = min(max(1.25 - u.noise * 5, 0.35), 1)
                u.sharpen *= calm
                u.detail = 1 + (u.detail - 1) * calm
                var pixels: [Float16] = []
                for v in plan.guide { pixels += [Float16(v.x), Float16(v.y)] }
                guide = PhotoFixer.texture(processor.device, .rg16Float, small.width, small.height, pixels, 4) ?? blank
            }
        }

        if usesProcessor {
            guard !isLight, u.enhance == 0 else { return nil }
            return runOnProcessor(image, extent: extent, u: u, gain: u.spot > 0 ? repair.fix.gain : nil,
                                  haze: SmallMap(values: hazeMap, width: hazeWidth, height: hazeHeight), space: output)
        }
        let margin = PhotoFixer.margin, strip = PhotoFixer.strip
        let rowBytes = width * 16, outBytes = width * 8
        guard let source = processor.device.makeBuffer(length: rowBytes * (strip + 2 * margin), options: .storageModeShared),
              let target = processor.device.makeBuffer(length: outBytes * strip, options: .storageModeShared) else { return nil }
        var result = Data(count: outBytes * height)
        for top in stride(from: 0, to: height, by: strip) {
            let rows = min(strip, height - top)
            let above = min(margin, top), below = min(margin, height - top - rows)
            let all = above + rows + below
            let bounds = CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + rows + below), width: extent.width, height: CGFloat(all))
            context.render(image, toBitmap: source.contents(), rowBytes: rowBytes, bounds: bounds, format: .RGBAf, colorSpace: input)
            u.top = Float(top)
            u.width = UInt32(width)
            u.rows = UInt32(all)
            u.skip = UInt32(above)
            guard let commands = processor.commandQueue.makeCommandBuffer(),
                  let encoder = commands.makeComputeCommandEncoder() else { return nil }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(source, offset: 0, index: 0)
            encoder.setBuffer(target, offset: 0, index: 1)
            encoder.setBytes(&u, length: MemoryLayout<PhotoUniforms>.stride, index: 2)
            encoder.setTexture(repair.fix.gain ?? blank, index: 0)
            encoder.setTexture(veil, index: 1)
            encoder.setTexture(guide, index: 2)
            processor.dispatch(encoder, pipeline, width: width, height: rows)
            encoder.endEncoding()
            processor.commit(commands)
            commands.waitUntilCompleted()
            guard commands.status == .completed else { return nil }
            result.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                memcpy(base + top * outBytes, target.contents(), rows * outBytes)
            }
        }
        guard let provider = CGDataProvider(data: result as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: outBytes,
                       space: output, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    /// A small picture that is read between its points, like a texture.
    private struct SmallMap {
        var values: [SIMD3<Float>]
        var width: Int
        var height: Int

        init(values: [SIMD3<Float>], width: Int, height: Int) {
            (self.values, self.width, self.height) = (values, width, height)
        }

        init?(_ texture: MTLTexture) {
            guard texture.pixelFormat == .rgba16Float else { return nil }
            (width, height) = (texture.width, texture.height)
            var raw = [Float16](repeating: 0, count: width * height * 4)
            texture.getBytes(&raw, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            var list = [SIMD3<Float>](repeating: .zero, count: width * height)
            for i in list.indices {
                let r = Float(raw[i * 4]), g = Float(raw[i * 4 + 1]), b = Float(raw[i * 4 + 2])
                list[i] = SIMD3<Float>(r, g, b)
            }
            values = list
        }

        @inline(__always) func at(_ u: Float, _ v: Float, _ p: UnsafePointer<SIMD3<Float>>) -> SIMD3<Float> {
            let x = min(max(u * Float(width) - 0.5, 0), Float(width - 1)), y = min(max(v * Float(height) - 0.5, 0), Float(height - 1))
            let i = min(Int(x), max(width - 2, 0)), j = min(Int(y), max(height - 2, 0))
            let r = min(i + 1, width - 1), b = min(j + 1, height - 1), fx = x - Float(i), fy = y - Float(j)
            let top = p[j * width + i] + (p[j * width + r] - p[j * width + i]) * fx
            let low = p[b * width + i] + (p[b * width + r] - p[b * width + i]) * fx
            return top + (low - top) * fy
        }
    }

    /// The same as finishPhoto in Shaders.txt without Enhance.
    private func runOnProcessor(_ image: CIImage, extent: CGRect, u: PhotoUniforms, gain: MTLTexture?, haze: SmallMap,
                                space: CGColorSpace) -> CGImage? {
        let width = Int(extent.width), height = Int(extent.height), strip = PhotoFixer.strip, rowBytes = width * 16
        let spots = gain.flatMap { SmallMap($0) }
        guard let source = malloc(rowBytes * strip), let target = malloc(width * 8 * height) else { return nil }
        defer { free(source) }
        let result = Data(bytesNoCopy: target, count: width * 8 * height, deallocator: .free)
        for top in stride(from: 0, to: height, by: strip) {
            let rows = min(strip, height - top)
            autoreleasepool {
                context.render(image, toBitmap: source, rowBytes: rowBytes,
                               bounds: CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + rows), width: extent.width, height: CGFloat(rows)),
                               format: .RGBAf, colorSpace: space)
            }
            let pixels = source.assumingMemoryBound(to: SIMD4<Float>.self), out = target.assumingMemoryBound(to: UInt16.self)
            haze.values.withUnsafeBufferPointer { hazeValues in
                (spots?.values ?? []).withUnsafeBufferPointer { spotValues in
                    DispatchQueue.concurrentPerform(iterations: rows) { y in
                        var count = Int32(width * 3)
                        var light = [Float](repeating: 0, count: width * 3)
                        var power = [Float](repeating: 1.1363636, count: width * 3)
                        let line = pixels + y * width
                        for x in 0..<width {
                            for c in 0..<3 {
                                let n = min(max(line[x][c], 0), 1)
                                light[x * 3 + c] = n * 3.2179972 * 0.3488713 / (3.2179972 + 0.3488713 - n * 3.2179972)
                            }
                        }
                        light.withUnsafeMutableBufferPointer { vvpowf($0.baseAddress!, power, $0.baseAddress!, &count) }
                        let v = (Float(y + top) + 0.5) / u.size.y
                        for x in 0..<width {
                            var c = SIMD3(light[x * 3], light[x * 3 + 1], light[x * 3 + 2])
                            let h = (Float(x) + 0.5) / u.size.x
                            if let spots, let base = spotValues.baseAddress {
                                c *= spots.at(0.5 + (h - 0.5) * u.scale.x, 0.5 + (v - 0.5) * u.scale.y, base)
                            }
                            if u.haze > 0, let base = hazeValues.baseAddress {
                                let all: SIMD3<Float> = c + haze.at(h, v, base) * u.haze + 0.00001
                                c = c * c / all / (1 - u.haze)
                            }
                            light[x * 3] = max(c.x, 0)
                            light[x * 3 + 1] = max(c.y, 0)
                            light[x * 3 + 2] = max(c.z, 0)
                        }
                        for i in power.indices { power[i] = 0.88 }
                        light.withUnsafeMutableBufferPointer { vvpowf($0.baseAddress!, power, $0.baseAddress!, &count) }
                        let to = out + (y + top) * width * 4
                        for x in 0..<width {
                            for c in 0..<3 {
                                let p = light[x * 3 + c]
                                let n = p * (3.2179972 + 0.3488713) / (3.2179972 * (0.3488713 + p))
                                to[x * 4 + c] = UInt16(min(n, 1) * 65535 + 0.5)
                            }
                            to[x * 4 + 3] = 65535
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: result as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8, space: space,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func clearCaches() { context.clearCaches() }

    /// Grain of a normal photo, about 0.01 (clean) to 0.3.
    func noiseLevel(of image: CIImage) -> Float {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3), min(image.extent.width, image.extent.height) > 330 else { return 0.01 }
        return noise(of: image, extent: image.extent.integral, space: space, isLight: false)
    }

    private func pixels(_ image: CIImage, _ bounds: CGRect, _ space: CGColorSpace) -> [SIMD4<Float>] {
        let width = Int(bounds.width), height = Int(bounds.height)
        var values = [SIMD4<Float>](repeating: .zero, count: width * height)
        values.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.render(image, toBitmap: base, rowBytes: width * 16, bounds: bounds, format: .RGBAf, colorSpace: space)
        }
        return values
    }

    private func smallCopy(_ image: CIImage, extent: CGRect, space: CGColorSpace,
                           isLight: Bool) -> (light: [SIMD3<Float>], width: Int, height: Int)? {
        let factor = min(1, 320 / max(extent.width, extent.height))
        let moved = image.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: factor, kCIInputAspectRatioKey: 1.0])
        let width = max(8, Int(extent.width * factor)), height = max(8, Int(extent.height * factor))
        let values = pixels(moved, CGRect(x: 0, y: 0, width: width, height: height), space)
        let light = values.map { v -> SIMD3<Float> in
            let c = SIMD3(v.x, v.y, v.z)
            if isLight { return pointwiseMax(c, .zero) }
            let n: SIMD3<Float> = pointwiseMin(pointwiseMax(c, .zero), .one)
            return SIMD3(PhotoPlan.light(n.x), PhotoPlan.light(n.y), PhotoPlan.light(n.z))
        }
        return (light, width, height)
    }

    /// Usual difference of neighbouring pixels, in stops, from nine small squares. The calmest ones count.
    private func noise(of image: CIImage, extent: CGRect, space: CGColorSpace, isLight: Bool) -> Float {
        let side = 64
        var found: [Float] = []
        for j in 0..<3 {
            for i in 0..<3 {
                let x = (extent.minX + extent.width * (0.2 + 0.3 * CGFloat(i))).rounded(), y = (extent.minY + extent.height * (0.2 + 0.3 * CGFloat(j))).rounded()
                let values = pixels(image, CGRect(x: x, y: y, width: CGFloat(side), height: CGFloat(side)), space).map { v -> Float in
                    let level: Float = max(0.2126 * v.x + 0.7152 * v.y + 0.0722 * v.z, 0)
                    return log2(max(isLight ? level : PhotoPlan.light(min(level, 1)), 0.0004))
                }
                var off: [Float] = []
                for y in 1..<(side - 1) {
                    for x in 1..<(side - 1) {
                        let k = y * side + x
                        off.append(abs(values[k] - (values[k - 1] + values[k + 1] + values[k - side] + values[k + side]) / 4))
                    }
                }
                off.sort()
                found.append(off[off.count / 2] * 1.4826)
            }
        }
        found.sort()
        return min(max(found[0], 0.01), 0.3)
    }

    private static func texture<T>(_ device: MTLDevice, _ format: MTLPixelFormat, _ width: Int, _ height: Int,
                                   _ pixels: [T], _ bytes: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = format
        descriptor.width = width
        descriptor.height = height
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * bytes)
        }
        return texture
    }
}
