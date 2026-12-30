import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Turns a ProRAW photo into a flat 10-bit log picture, with the same curve and colours as the log video.
enum LogPhoto {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func make(from dng: Data, repair: PhotoRepair? = nil) -> Data? {
        autoreleasepool {
            guard let filter = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else { return nil }
            // Everything that makes a finished picture is turned off, only scene light is left.
            filter.boostAmount = 0
            filter.shadowBias = 0
            filter.isGamutMappingEnabled = false
            filter.extendedDynamicRangeAmount = 2
            if filter.isLocalToneMapSupported { filter.localToneMapAmount = 0 }
            if filter.isContrastSupported { filter.contrastAmount = 0 }
            if let repair, repair.isActive {
                let turn = filter.orientation
                filter.orientation = .up
                guard let image = filter.outputImage, let picture = repair.fixer.run(image, repair: repair, isLight: true) else { return nil }
                return write(CIImage(cgImage: picture).oriented(turn), properties: filter.properties)
            }
            guard let image = filter.outputImage, let picture = encode(image) else { return nil }
            return write(CIImage(cgImage: picture), properties: filter.properties)
        }
    }

    /// Log value for every possible half-precision number.
    private static let curve: [UInt16] = (0...UInt16.max).map { bits in
        let light = Float(Float16(bitPattern: bits))
        guard light.isFinite else { return light > 0 ? 65535 : 0 }
        let value: Float
        if light >= 0.01 {
            value = 0.08550479 * log2(light + 0.00964052) + 0.69336945
        } else {
            let d = max(light + 0.05641088, 0)
            value = 47.28711236 * d * d
        }
        return UInt16(min(max(value, 0), 1) * 65535 + 0.5)
    }

    private static func encode(_ image: CIImage) -> CGImage? {
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020),
              let output = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height), band = 512
        guard width > 0, height > 0, width < 20_000, height < 20_000 else { return nil }
        var result = Data(count: width * height * 8)
        var part = [UInt16](repeating: 0, count: width * band * 4)      // half-precision numbers
        // Row by row bands keep the memory low for 48 MP.
        for top in stride(from: 0, to: height, by: band) {
            let rows = min(band, height - top)
            let bounds = CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + rows), width: extent.width, height: CGFloat(rows))
            part.withUnsafeMutableBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                context.render(image, toBitmap: base, rowBytes: width * 8, bounds: bounds, format: .RGBAh, colorSpace: linear)
            }
            result.withUnsafeMutableBytes { bytes in
                let target = bytes.bindMemory(to: UInt16.self)
                let start = top * width * 4
                curve.withUnsafeBufferPointer { curve in
                    part.withUnsafeBufferPointer { source in
                        for i in 0..<(rows * width) {
                            target[start + i * 4] = curve[Int(source[i * 4])]
                            target[start + i * 4 + 1] = curve[Int(source[i * 4 + 1])]
                            target[start + i * 4 + 2] = curve[Int(source[i * 4 + 2])]
                            target[start + i * 4 + 3] = 65535
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: result as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                       space: output, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    private static func write(_ picture: CIImage, properties: [AnyHashable: Any]) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var all: [String: Any] = [:]
        for (key, value) in properties { if let key = key as? String { all[key] = value } }
        let image = picture.settingProperties(PhotoGrader.cleaned(all))
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return try? context.heif10Representation(of: image, colorSpace: space, options: [quality: 0.95])
    }
}
