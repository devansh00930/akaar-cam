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
            // Apple stores ProRAW darker than it shows it. The log photo gets the brightness of the normal photo.
            let stops = filter.isLocalToneMapSupported ? brightness(of: dng, like: filter) : 0
            func lit(_ image: CIImage) -> CIImage {
                stops == 0 ? image : image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
            }
            if let repair, repair.isActive {
                let turn = filter.orientation
                filter.orientation = .up
                guard let image = filter.outputImage, let picture = repair.fixer.run(lit(image), repair: repair, isLight: true) else { return nil }
                return write(CIImage(cgImage: picture).oriented(turn), properties: filter.properties)
            }
            guard let image = filter.outputImage, let picture = encode(lit(image)) else { return nil }
            return write(CIImage(cgImage: picture), properties: filter.properties)
        }
    }

    /// The finished photo as log: clean and with the iPhone's own light, white is at 69 %. The same numbers as Apple Log in Rec. 2020.
    static func flat(from photo: Data, repair: PhotoRepair? = nil) -> Data? {
        autoreleasepool {
            guard let plain = CIImage(data: photo) else { return nil }
            let turn = CGImagePropertyOrientation(rawValue: (plain.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1) ?? .up
            var image = plain
            if let repair, repair.isActive {
                guard let fixed = repair.fixer.run(plain, repair: repair, isLight: false) else { return nil }
                image = CIImage(cgImage: fixed)
            }
            guard let picture = encode(image.oriented(turn)) else { return nil }
            return write(CIImage(cgImage: picture), properties: plain.properties)
        }
    }

    /// For the live picture: from the log of the preview to the log that `flat` saves.
    static let preview: LUTTable = {
        let n = 33, a: Float = 3.2179972, b: Float = 0.3488713
        func back(_ p: Float) -> Float { p >= 0.20855 ? exp2((p - 0.69336945) / 0.08550479) - 0.00964052 : (max(p, 0) / 47.28711236).squareRoot() - 0.05641088 }
        func code(_ light: Float) -> Float {
            let d = max(light + 0.05641088, 0)
            return light >= 0.01 ? 0.08550479 * log2(light + 0.00964052) + 0.69336945 : 47.28711236 * d * d
        }
        /// Light of the scene -> normal picture -> light of the normal picture
        func shown(_ scene: Float) -> Float {
            let x = powf(max(scene, 0), 1 / 1.1363636), v = min(x * (a + b) / (a * (b + x)), 1)
            return v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
        }
        var rgb: [Float] = []
        rgb.reserveCapacity(n * n * n * 3)
        for i in 0..<(n * n * n) {
            let wide = SIMD3(back(Float(i % n) / 32), back(Float(i / n % n) / 32), back(Float(i / n / n) / 32))
            let c = SIMD3(shown((wide * SIMD3(1.660491, -0.587641, -0.072850)).sum()), shown((wide * SIMD3(-0.124550, 1.132900, -0.008349)).sum()),
                          shown((wide * SIMD3(-0.018151, -0.100579, 1.118730)).sum()))
            rgb.append(code((c * SIMD3(0.627404, 0.329283, 0.043313)).sum()))
            rgb.append(code((c * SIMD3(0.069097, 0.919540, 0.011362)).sum()))
            rgb.append(code((c * SIMD3(0.016392, 0.088013, 0.895595)).sum()))
        }
        return .float(size: n, rgb: rgb)
    }()

    /// How many stops the finished photo is brighter than the plain light in the file.
    static func brightness(of dng: Data, like plain: CIRAWFilter) -> Float {
        guard let finished = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image"),
              let normal = CGColorSpace(name: CGColorSpace.sRGB), let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return 0 }
        func levels(_ image: CIImage?, _ space: CGColorSpace) -> [Float]? {
            guard let image, image.extent.width > 16, image.extent.height > 16 else { return nil }
            let e = image.extent, n = 96
            let small = image.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .applyingGaussianBlur(sigma: Double(e.width) / 200)
                .transformed(by: CGAffineTransform(scaleX: CGFloat(n) / e.width, y: CGFloat(n) / e.height))
            var pixels = [Float](repeating: 0, count: n * n * 4)
            context.render(small, toBitmap: &pixels, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBAf, colorSpace: space)
            var values: [Float] = []
            for i in 0..<(n * n) {
                let red: Float = 0.2126 * pixels[i * 4], green: Float = 0.7152 * pixels[i * 4 + 1], blue: Float = 0.0722 * pixels[i * 4 + 2]
                values.append(red + green + blue)
            }
            return values
        }
        guard let shown = levels(finished.outputImage, normal), let light = levels(plain.outputImage, linear) else { return 0 }
        var ratios: [Float] = []
        for (a, b) in zip(shown, light) where a > 0.12 && a < 0.85 && b > 0.0005 { ratios.append(log2(PhotoPlan.light(a) / b)) }
        guard ratios.count > 200 else { return 0 }
        ratios.sort()
        return min(max(ratios[ratios.count / 2], 0), 3)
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
