import CoreVideo
import Foundation
import ImageIO
import Metal

/// Must match RawUniforms in Shaders.txt
struct RawUniforms {
    var row0 = SIMD4<Float>(1, 0, 0, 0)
    var row1 = SIMD4<Float>(0, 1, 0, 0)
    var row2 = SIMD4<Float>(0, 0, 1, 0)
    var gain = SIMD4<Float>(1, 1, 1, 1)
    var vignette = SIMD4<Float>(0, 0, 0, 0)
    var lens = SIMD4<Float>(0, 0, 0, 0)
    var crop = SIMD2<UInt32>(0, 0)
    var red = SIMD2<UInt32>(0, 0)
    var black: Float = 0
    var invRange: Float = 1
    var unused = SIMD2<Float>(0, 0)
}

/// Turns 14-bit sensor frames into flat log pictures.
/// This skips Apple's sharpening, noise reduction and local tone mapping.
final class RawDeveloper {
    private let processor: FrameProcessor
    private var ring: [MTLTexture] = []
    private var next = 0

    init(processor: FrameProcessor) {
        self.processor = processor
    }

    /// Returns the log picture and the log level where the sensor clips. `metadata` is AVCapturePhoto.metadata.
    /// `size` is cut from the middle of the sensor.
    func develop(_ raw: CVPixelBuffer, metadata: [String: Any], size: (width: Int, height: Int)) -> (texture: MTLTexture, clip: Float)? {
        let width = CVPixelBufferGetWidth(raw), height = CVPixelBufferGetHeight(raw)
        guard width >= size.width, height >= size.height,
              let red = RawDeveloper.redPosition(CVPixelBufferGetPixelFormatType(raw)),
              let output = nextTexture(size.width, size.height) else { return nil }
        let dng = metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any] ?? [:]

        var u = RawUniforms()
        u.red = red
        u.crop = SIMD2(UInt32((width - size.width) / 2 & ~1), UInt32((height - size.height) / 2 & ~1))

        let blacks = RawDeveloper.numbers(dng["BlackLevel"])
        let black = blacks.isEmpty ? 528 : blacks.reduce(0, +) / Double(blacks.count)
        let white = RawDeveloper.numbers(dng["WhiteLevel"]).first ?? 16383
        u.black = Float(black)
        u.invRange = Float(1 / max(white - black, 1))

        let color = RawDeveloper.color(from: dng)
        let matrix = (color.toRec2020() ?? RawDeveloper.plainMatrix).values.map { Float($0) }
        u.row0 = SIMD4(matrix[0], matrix[1], matrix[2], 0)
        u.row1 = SIMD4(matrix[3], matrix[4], matrix[5], 0)
        u.row2 = SIMD4(matrix[6], matrix[7], matrix[8], 0)
        // The strongest channel of neutral keeps gain 1, so every channel clips at 1 or above.
        let balance = color.neutral.max() / color.neutral
        let exposure = pow(2, RawDeveloper.numbers(dng["BaselineExposure"]).first ?? 0)
        u.gain = SIMD4(Float(balance.x), Float(balance.y), Float(balance.z), Float(exposure))

        let k = RawDeveloper.numbers(dng["FixVignetteRadial"])
        if k.count >= 5 {
            let centreX = (k.count >= 7 ? k[5] : 0.5) * Double(width)
            let centreY = (k.count >= 7 ? k[6] : 0.5) * Double(height)
            let farX = max(centreX, Double(width) - centreX), farY = max(centreY, Double(height) - centreY)
            let edge = 1 + k[0] + k[1] + k[2] + k[3] + k[4]
            if edge > 0.8, edge < 5 {
                u.vignette = SIMD4(Float(k[0]), Float(k[1]), Float(k[2]), Float(k[3]))
                u.lens = SIMD4(Float(k[4]), Float(centreX), Float(centreY), Float(1 / (farX * farX + farY * farY)))
            }
        }
        guard processor.develop(raw: raw, uniforms: u, into: output) else { return nil }
        let clip = 0.08550479 * log2(0.92 * Float(exposure) + 0.00964052) + 0.69336945
        return (output, min(clip, 0.98))
    }

    private func nextTexture(_ width: Int, _ height: Int) -> MTLTexture? {
        if ring.first?.width != width || ring.first?.height != height {
            let descriptor = MTLTextureDescriptor()
            descriptor.pixelFormat = .rgba16Float
            descriptor.width = width
            descriptor.height = height
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            ring = (0..<4).compactMap { _ in processor.device.makeTexture(descriptor: descriptor) }
        }
        guard !ring.isEmpty else { return nil }
        next = (next + 1) % ring.count
        return ring[next]
    }

    private static func redPosition(_ format: OSType) -> SIMD2<UInt32>? {
        switch format {
        case kCVPixelFormatType_14Bayer_RGGB: return SIMD2(0, 0)
        case kCVPixelFormatType_14Bayer_GRBG: return SIMD2(1, 0)
        case kCVPixelFormatType_14Bayer_GBRG: return SIMD2(0, 1)
        case kCVPixelFormatType_14Bayer_BGGR: return SIMD2(1, 1)
        default: return nil
        }
    }

    private static func color(from dng: [String: Any]) -> RawColor {
        var color = RawColor()
        let neutral = numbers(dng["AsShotNeutral"])
        if neutral.count == 3, neutral.allSatisfy({ $0 > 0 }) {
            color.neutral = SIMD3(neutral[0], neutral[1], neutral[2])
        }
        let first = numbers(dng["ColorMatrix1"]), second = numbers(dng["ColorMatrix2"])
        if first.count == 9 { color.matrix1 = Matrix3(first) }
        if second.count == 9 { color.matrix2 = Matrix3(second) }
        if let light = numbers(dng["CalibrationIlluminant1"]).first { color.kelvin1 = RawColor.kelvin(illuminant: Int(light)) }
        if let light = numbers(dng["CalibrationIlluminant2"]).first { color.kelvin2 = RawColor.kelvin(illuminant: Int(light)) }
        return color
    }

    /// Used only when a frame comes without colour data: treats the camera as sRGB.
    private static let plainMatrix = Matrix3([0.627404, 0.329283, 0.043313,
                                              0.069097, 0.919540, 0.011362,
                                              0.016391, 0.088013, 0.895595])

    private static func numbers(_ value: Any?) -> [Double] {
        if let number = value as? NSNumber { return [number.doubleValue] }
        if let list = value as? [Any] { return list.compactMap { ($0 as? NSNumber)?.doubleValue } }
        return []
    }
}
