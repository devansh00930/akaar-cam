import CoreGraphics
import CoreVideo
import Foundation

/// The numbers of a 3D LUT, red changing fastest.
enum LUTTable {
    case packed(size: Int, data: Data, offset: Int)   // 10 bits per channel
    case float(size: Int, rgb: [Float])

    func apply(to log: [SIMD3<Float>]) -> [SIMD3<Float>] {
        switch self {
        case .packed(let size, let data, let offset):
            return data.withUnsafeBytes { raw in
                ThumbnailScene.apply(size: size, to: log) { index in
                    let v = raw.loadUnaligned(fromByteOffset: offset + index * 4, as: UInt32.self)
                    return SIMD3(Float(v & 1023), Float((v >> 10) & 1023), Float((v >> 20) & 1023)) / 1023
                }
            }
        case .float(let size, let rgb):
            return ThumbnailScene.apply(size: size, to: log) { index in
                SIMD3(rgb[index * 3], rgb[index * 3 + 1], rgb[index * 3 + 2])
            }
        }
    }
}

/// A small log version of one camera frame. Uses the same maths as Shaders.txt.
struct ThumbnailScene {
    static let side = 120
    private let log: [SIMD3<Float>]

    /// From a frame that is already in log (RAW mode).
    init(logPixels: [SIMD4<Float>], mirror: Bool) {
        let side = ThumbnailScene.side
        log = logPixels.indices.map { index in
            let column = index % side
            let source = mirror ? index - column + side - 1 - column : index
            let p = logPixels[source]
            return SIMD3(p.x, p.y, p.z)
        }
    }

    /// How bright the scene is, from black (first) to clipped (last), as bars of 0...1.
    func histogram(bars: Int) -> [Float] {
        var counts = [Float](repeating: 0, count: bars)
        for p in log {
            let luma = 0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z
            counts[min(max(Int(luma * Float(bars)), 0), bars - 1)] += 1
        }
        let top = max(counts.max() ?? 1, 1)
        return counts.map { ($0 / top).squareRoot() }
    }

    init?(frame: CVPixelBuffer, mirror: Bool, eightBit: Bool = false) {
        guard CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(frame, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(frame, 1) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(frame, 0)
        let height = CVPixelBufferGetHeightOfPlane(frame, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        let side = ThumbnailScene.side
        guard width >= height, height >= side else { return nil }

        // Square from the middle, turned from landscape to portrait.
        let step = Double(height) / Double(side)
        let left = Double(width - height) / 2
        let half = max(1, Int(step / 4))
        let bt601 = eightBit && FrameProcessor.usesBT601(frame)
        var pixels = [SIMD3<Float>]()
        pixels.reserveCapacity(side * side)
        for row in 0..<side {
            let x = Int(left + (Double(row) + 0.5) * step)
            for column in 0..<side {
                let across = mirror ? side - 1 - column : column
                let y = height - 1 - Int((Double(across) + 0.5) * step)
                var luma: Float = 0
                for (dx, dy) in [(-half, -half), (half, -half), (-half, half), (half, half)] {
                    let sx = min(max(x + dx, 0), width - 1)
                    let sy = min(max(y + dy, 0), height - 1)
                    luma += eightBit ? Float(yBase.load(fromByteOffset: sy * yRow + sx, as: UInt8.self))
                                     : Float(yBase.load(fromByteOffset: sy * yRow + sx * 2, as: UInt16.self))
                }
                if eightBit {
                    let place = (y / 2) * cRow + (x / 2) * 2
                    let cb = (Float(cBase.load(fromByteOffset: place, as: UInt8.self)) - 128) / 255
                    let cr = (Float(cBase.load(fromByteOffset: place + 1, as: UInt8.self)) - 128) / 255
                    let light = luma / 4 / 255
                    let rgb = bt601
                        ? SIMD3(light + 1.402 * cr, light - 0.344136 * cb - 0.714136 * cr, light + 1.772 * cb)
                        : SIMD3(light + 1.5748 * cr, light - 0.187324 * cb - 0.468124 * cr, light + 1.8556 * cb)
                    pixels.append(ThumbnailScene.normalToLog(rgb))
                    continue
                }
                let chroma = (y / 2) * cRow + (x / 2) * 4
                let cb = Float(cBase.load(fromByteOffset: chroma, as: UInt16.self))
                let cr = Float(cBase.load(fromByteOffset: chroma + 2, as: UInt16.self))
                // 10-bit values sit in the top bits of 16.
                pixels.append(ThumbnailScene.toLog(y: (luma / 4 / 64 - 64) / 876,
                                                   cb: (cb / 64 - 512) / 896,
                                                   cr: (cr / 64 - 512) / 896))
            }
        }
        log = pixels
    }

    static func toLog(y: Float, cb: Float, cr: Float) -> SIMD3<Float> {
        SIMD3(curve(y + 1.4746 * cr),
              curve(y - 0.16455313 * cb - 0.57135313 * cr),
              curve(y + 1.8814 * cb))
    }

    /// Same as normalToLog in Shaders.txt: undoes the Natural look of a normal picture.
    static func normalToLog(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        func scene(_ value: Float) -> Float {
            let v = min(max(value, 0), 1)
            let x = v * 3.2179972 * 0.3488713 / (3.2179972 + 0.3488713 - v * 3.2179972)
            return pow(max(x, 0), 1.1363636)
        }
        let s = SIMD3(scene(rgb.x), scene(rgb.y), scene(rgb.z))
        return SIMD3(encode((s * SIMD3(0.627404, 0.329283, 0.043313)).sum()),
                     encode((s * SIMD3(0.069097, 0.919540, 0.011362)).sum()),
                     encode((s * SIMD3(0.016392, 0.088013, 0.895595)).sum()))
    }

    private static func encode(_ r: Float) -> Float {
        let d = max(r + 0.05641088, 0)
        let p = r >= 0.01 ? 0.08550479 * log2(r + 0.00964052) + 0.69336945 : 47.28711236 * d * d
        return min(max(p, 0), 1)
    }

    private static func curve(_ value: Float) -> Float {
        let v = min(max(value, 0), 1.09)
        let scene = v <= 0.5 ? v * v / 3 : (exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12
        return encode(scene * 3.774)
    }

    /// Applies a LUT (nil = plain log) and returns a square picture.
    func image(with table: LUTTable?) -> CGImage? {
        let colors = table.map { $0.apply(to: log) } ?? log
        var bytes = [UInt8](repeating: 255, count: colors.count * 4)
        for (i, color) in colors.enumerated() {
            for channel in 0..<3 {
                bytes[i * 4 + channel] = UInt8(min(max(color[channel], 0), 1) * 255 + 0.5)
            }
        }
        let side = ThumbnailScene.side
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.itur_709) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    static func apply(size n: Int, to pixels: [SIMD3<Float>], entry: (Int) -> SIMD3<Float>) -> [SIMD3<Float>] {
        pixels.map { pixel in
            let p = pixel * Float(n - 1)
            let r = min(Int(p.x), n - 2), g = min(Int(p.y), n - 2), b = min(Int(p.z), n - 2)
            let f = p - SIMD3(Float(r), Float(g), Float(b))
            let i = r + n * (g + n * b)
            func along(_ start: Int) -> SIMD3<Float> {
                entry(start) * (1 - f.x) + entry(start + 1) * f.x
            }
            let near = along(i) * (1 - f.y) + along(i + n) * f.y
            let far = along(i + n * n) * (1 - f.y) + along(i + n * n + n) * f.y
            return near * (1 - f.z) + far * f.z
        }
    }
}
