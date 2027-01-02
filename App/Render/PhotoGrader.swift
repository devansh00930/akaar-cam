import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Edits that a LUT cannot do, all 0...1.
struct PhotoEffects {
    var sharpen: Float = 0
    var vignette: Float = 0
    var blur: Float = 0
    /// Portrait: the f-number, 0 = off. And where the user tapped, on the picture as the sensor sees it.
    var stop: Float = 0
    var focus: SIMD2<Float>?

    /// For the green look: dark photos are made brighter first, and the look gets as strong as there is green in the photo.
    static let greenVignette: Float = 0.7
    var adapts = false

    /// Without Portrait, which comes after everything else.
    var isEmpty: Bool { sharpen == 0 && vignette == 0 && blur == 0 }
}

/// Applies a LUT and edits to a finished photo at full size.
enum PhotoGrader {
    static let cubeSize = 48
    private static let shared = CIContext(options: [.cacheIntermediates: false])

    /// A cube that takes a normal photo colour and returns the graded one (RGBA floats, red fastest).
    /// `clear` brings whites back that a LUT makes dull, 0...1.
    static func cube(for table: LUTTable, strength: Float, lift: Float = 1, clear: Float = 0) -> [Float] {
        let n = cubeSize
        var normal: [SIMD3<Float>] = []
        normal.reserveCapacity(n * n * n)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    normal.append(SIMD3(Float(r), Float(g), Float(b)) / Float(n - 1))
                }
            }
        }
        let graded = table.apply(to: normal.map { ThumbnailScene.normalToLog(lift > 1 ? lifted($0, lift) : $0) })
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 4)
        for (before, after) in zip(normal, graded) {
            var color = before + (after - before) * strength
            if clear > 0 {
                let bright = lift > 1 ? lifted(before, lift) : before
                let w = min(max((bright.max() - 0.72) / 0.28, 0), 1) * clear
                color += (pointwiseMax(color, bright) - color) * w
            }
            values += [color.x, color.y, color.z, 1]
        }
        return values
    }

    /// Brighter middle tones, black and white stay.
    private static func lifted(_ c: SIMD3<Float>, _ k: Float) -> SIMD3<Float> {
        func light(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
        func shown(_ y: Float) -> Float { y <= 0.0031308 ? y * 12.92 : 1.055 * powf(y, 1 / 2.4) - 0.055 }
        // The same factor for all three, or strong colours would turn pale.
        let gain = k / (1 + (k - 1) * light(c.max()))
        return SIMD3(shown(light(c.x) * gain), shown(light(c.y) * gain), shown(light(c.z) * gain))
    }

    /// `lift` is how much light a photo needs to be as bright as the one that the green look was made from.
    /// `green` is 0 for a pot on a grey floor and 1 for a picture full of leaves.
    static func measure(_ image: CIImage, context: CIContext) -> (lift: Float, green: Float) {
        let e = image.extent, n = 64
        guard e.width > 64, e.height > 64, let linear = CGColorSpace(name: CGColorSpace.linearSRGB) else { return (1, 1) }
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(n) / e.width, y: CGFloat(n) / e.height))
        var pixels = [Float](repeating: 0, count: n * n * 4)
        context.render(small, toBitmap: &pixels, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBAf, colorSpace: linear)
        var light: [Float] = []
        var leaves: Float = 0
        for i in 0..<(n * n) {
            let c = SIMD3(max(pixels[i * 4], 0), max(pixels[i * 4 + 1], 0), max(pixels[i * 4 + 2], 0))
            light.append(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z)
            // The hue in OKLab: yellow-green to green, and not nearly grey.
            let l = cbrtf(0.41222 * c.x + 0.53633 * c.y + 0.05145 * c.z), m = cbrtf(0.21190 * c.x + 0.68070 * c.y + 0.10740 * c.z)
            let s = cbrtf(0.08830 * c.x + 0.28172 * c.y + 0.62998 * c.z)
            let a = 1.97800 * l - 2.42859 * m + 0.45059 * s, b = 0.02590 * l + 0.78277 * m - 0.80868 * s
            let hue = atan2f(b, a) * 180 / .pi
            if hypotf(a, b) > 0.07, hue > 105, hue < 160 { leaves += 1 }
        }
        light.sort()
        let t = min(max((leaves / Float(n * n) - 0.10) / 0.40, 0), 1)
        // A bright flower in front of a dark background needs less than the middle of the picture says.
        let middle = min(max(powf(0.319 / max(light[n * n / 2], 0.001), 0.7), 1), 2.6)
        let bright = min(powf(0.60 / max(light[n * n * 9 / 10], 0.001), 0.7), 2.6)
        return (max(1, min(middle, (middle * bright).squareRoot())), t * t * (3 - 2 * t))
    }

    static func grade(_ photo: Data, table: LUTTable?, strength: Float, effects: PhotoEffects = PhotoEffects(),
                      repair: PhotoRepair? = nil) -> Data? {
        autoreleasepool {
            guard var image = CIImage(data: photo, options: [.applyOrientationProperty: true]) else { return nil }
            let properties = image.properties
            // The lens fix comes first and works on the picture as the sensor sees it.
            if let repair, repair.isActive {
                guard let plain = CIImage(data: photo), let fixed = repair.fixer.run(plain, repair: repair, isLight: false) else { return nil }
                let turn = (plain.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
                image = CIImage(cgImage: fixed).oriented(CGImagePropertyOrientation(rawValue: turn) ?? .up)
            }
            return finish(image, original: photo, properties: properties, table: table, strength: strength, effects: effects)
        }
    }

    /// Edits, LUT and writing for an upright picture. `original` gives the HDR layer.
    /// `finished` are the same pixels in Display P3. They are used directly when there is nothing left to do.
    static func finish(_ image: CIImage, finished: CGImage? = nil, original: Data, properties: [String: Any], table: LUTTable?, strength: Float,
                       effects: PhotoEffects, quality: Double = 0.95, context given: CIContext? = nil,
                       pixels: UnsafeMutableRawPointer? = nil) -> Data? {
        // A given context works without the graphics chip.
        let context = given ?? shared
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var output = image
        let scene = effects.adapts && table != nil ? measure(image, context: context) : (lift: 1, green: 1)
        // An own position of the slider stays what it is.
        let vignette = effects.vignette == PhotoEffects.greenVignette ? effects.vignette * (0.36 + 0.64 * scene.green) : effects.vignette
        if effects.blur > 0 { output = blurBackground(output, amount: effects.blur, context: context) }
        if effects.sharpen > 0 {
            output = output.applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.9 * effects.sharpen,
                                                                             "inputRadius": 2.0])
        }
        if vignette > 0 { output = darkenEdges(output, amount: vignette) }
        if let table {
            guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
            let values = cube(for: table, strength: strength * (0.55 + 0.45 * scene.green), lift: scene.lift, clear: 0.6 * (1 - scene.green))
            let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
            filter.setValue(cubeSize, forKey: "inputCubeDimension")
            filter.setValue(data, forKey: "inputCubeData")
            filter.setValue(space, forKey: "inputColorSpace")
            filter.setValue(output, forKey: kCIInputImageKey)
            guard let graded = filter.outputImage else { return nil }
            output = graded
        }
        // LUTs are made for sRGB. Without one the photo keeps the wider colours of the iPhone.
        let target = table == nil ? CGColorSpace(name: CGColorSpace.displayP3) ?? space : space
        let isDone = finished != nil && table == nil && effects.isEmpty
        guard var picture = isDone ? finished : render(output, extent: image.extent.integral, space: target, context: context) else { return nil }
        context.clearCaches()
        if effects.stop > 0, let soft = PortraitBlur.apply(picture, original: original, stop: effects.stop, focus: effects.focus, avoidsGraphics: given != nil, into: isDone ? pixels : nil) {
            picture = soft
        }
        // The HDR layer makes bright parts glow on the iPhone screen. It only fits a photo that still looks the same.
        if table == nil, effects.blur == 0, effects.stop == 0, let glow = HDRLayer(original, usesProcessor: given != nil) {
            let details = cleaned(properties, notes: glow.notes, quality: quality)
            // The check opens the photo in HDR. For a very large one a small copy with the same layer is enough.
            var small: Data?
            if picture.width * picture.height > 16_000_000 {
                let k = 1500 / CGFloat(picture.width)
                let copy = CIImage(cgImage: picture).transformed(by: CGAffineTransform(scaleX: k, y: k))
                small = render(copy, extent: CGRect(x: 0, y: 0, width: 1500, height: (CGFloat(picture.height) * k).rounded(.down)), space: target, context: context)
                    .flatMap { write($0, properties: details, glow: glow) }
                if small == nil || !glow.isGood(in: small!) { return write(picture, properties: cleaned(properties, quality: quality)) }
            }
            if let result = write(picture, properties: details, glow: glow), small != nil || glow.isGood(in: result) { return result }
        }
        return write(picture, properties: cleaned(properties, quality: quality))
    }

    /// Blurs everything behind a person. A photo without a person stays as it is.
    private static func blurBackground(_ image: CIImage, amount: Float, context: CIContext) -> CIImage {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        PhotoBrain.avoidGraphics(request, context !== shared)
        let k = min(1, 2000 / max(image.extent.width, image.extent.height))
        let view = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let picture = context.createCGImage(view, from: view.extent.insetBy(dx: 0.5, dy: 0.5).integral.intersection(view.extent.integral)),
              (try? VNImageRequestHandler(cgImage: picture).perform([request])) != nil,
              let buffer = request.results?.first?.pixelBuffer else { return image }
        let small = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let average = small.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: small.extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: nil)
        guard pixel[0] > 2 else { return image }

        let extent = image.extent
        let mask = small
            .transformed(by: CGAffineTransform(scaleX: extent.width / small.extent.width, y: extent.height / small.extent.height))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        // The person is cut out before blurring, so no skin colour leaks into the background.
        let wide = mask
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 2.85, y: 0, z: 0, w: 0),
                                                          "inputBiasVector": CIVector(x: -0.285, y: 0, z: 0, w: 0)])
            .applyingFilter("CIColorClamp")
        let clear = CIImage(color: .clear).cropped(to: extent)
        let behind = clear.applyingFilter("CIBlendWithRedMask", parameters: ["inputBackgroundImage": image, "inputMaskImage": wide])
        let radius = Double(2 + 14 * amount) / 480 * Double(max(extent.width, extent.height))
        let blurred = behind.clampedToExtent()
            .applyingFilter("CIDiscBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: extent)
            .unpremultiplyingAlpha()
            .settingAlphaOne(in: extent)
        return image.applyingFilter("CIBlendWithRedMask", parameters: ["inputBackgroundImage": blurred, "inputMaskImage": mask])
    }

    private static func darkenEdges(_ image: CIImage, amount: Float) -> CIImage {
        let extent = image.extent
        let far = hypot(extent.width, extent.height) / 2
        guard let linear = CGColorSpace(name: CGColorSpace.linearSRGB),
              let edge = CIColor(red: pow(2, -2.4 * CGFloat(amount)), green: pow(2, -2.4 * CGFloat(amount)),
                                 blue: pow(2, -2.4 * CGFloat(amount)), colorSpace: linear),
              let gradient = CIFilter(name: "CIRadialGradient", parameters: [
            kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY), "inputRadius0": far * 0.4, "inputRadius1": far,
            "inputColor0": CIColor.white, "inputColor1": edge
        ])?.outputImage else { return image }
        return gradient.cropped(to: extent).applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
    }

    /// The finished pixels without a transparency channel. Made in strips, so 48 MP does not fill the memory.
    private static func render(_ image: CIImage, extent: CGRect, space: CGColorSpace, context: CIContext) -> CGImage? {
        let width = Int(extent.width), height = Int(extent.height), row = width * 4, strip = 1024
        guard width > 0, height > 0, let pixels = malloc(row * height) else { return nil }
        for top in stride(from: 0, to: height, by: strip) {
            autoreleasepool {
                let rows = min(strip, height - top)
                context.render(image, toBitmap: pixels + top * row, rowBytes: row,
                               bounds: CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + rows), width: extent.width, height: CGFloat(rows)),
                               format: .RGBA8, colorSpace: space)
            }
        }
        let data = Data(bytesNoCopy: pixels, count: row * height, deallocator: .free)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Keeps camera details, date and place. Apple's private notes describe the HDR layer of the
    /// original photo. That layer is gone after grading, and Photos shows a black picture if the notes stay.
    /// `notes` are given only when the HDR layer is written too.
    static func cleaned(_ all: [String: Any], notes: [String: Any]? = nil, quality: Double = 0.95) -> [String: Any] {
        var kept: [String: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] {
            kept[key as String] = all[key as String]
        }
        // The pixels are upright now, so the old rotation must not be used again.
        if var tiff = kept[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            kept[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if let notes { kept[kCGImagePropertyMakerAppleDictionary as String] = notes }
        kept[kCGImagePropertyOrientation as String] = 1
        kept[kCGImageDestinationLossyCompressionQuality as String] = quality
        return kept
    }

    private static func write(_ image: CGImage, properties: [String: Any], glow: HDRLayer? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        if let glow { CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, glow.info as CFDictionary) }
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// The HDR layer of an iPhone photo, turned upright like the finished picture.
struct HDRLayer {
    let info: [String: Any]
    let notes: [String: Any]
    private let usesProcessor: Bool

    init?(_ photo: Data, usesProcessor: Bool = false) {
        self.usesProcessor = usesProcessor
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil),
              let old = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [String: Any],
              let bytes = old[kCGImageAuxiliaryDataInfoData as String] as? Data,
              let shape = old[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any],
              let width = shape[kCGImagePropertyWidth as String] as? Int, let height = shape[kCGImagePropertyHeight as String] as? Int,
              let row = shape[kCGImagePropertyBytesPerRow as String] as? Int, bytes.count >= row * height, width <= row,
              (shape[kCGImagePropertyPixelFormat as String] as? NSNumber)?.uint32Value == kCVPixelFormatType_OneComponent8,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let all = properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] else { return nil }
        // Only the two numbers that say how bright the layer is.
        let kept = all.filter { $0.key == "33" || $0.key == "48" }
        guard kept.count == 2 else { return nil }
        notes = kept
        let turn = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let layer = CIImage(bitmapData: bytes, bytesPerRow: row, size: CGSize(width: width, height: height), format: .L8, colorSpace: nil)
            .oriented(CGImagePropertyOrientation(rawValue: turn) ?? .up)
        let extent = layer.extent.integral
        let newRow = (Int(extent.width) + 63) / 64 * 64
        var turned = Data(count: newRow * Int(extent.height))
        turned.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            CIContext(options: [.workingColorSpace: NSNull(), .useSoftwareRenderer: usesProcessor, .cacheIntermediates: false]).render(layer, toBitmap: base, rowBytes: newRow, bounds: extent, format: .L8, colorSpace: nil)
        }
        var next: [String: Any] = [
            kCGImageAuxiliaryDataInfoData as String: turned,
            kCGImageAuxiliaryDataInfoDataDescription as String: [
                kCGImagePropertyPixelFormat as String: Int(kCVPixelFormatType_OneComponent8),
                kCGImagePropertyWidth as String: Int(extent.width),
                kCGImagePropertyHeight as String: Int(extent.height),
                kCGImagePropertyBytesPerRow as String: newRow
            ] as [String: Any]
        ]
        if let more = old[kCGImageAuxiliaryDataInfoMetadata as String] { next[kCGImageAuxiliaryDataInfoMetadata as String] = more }
        info = next
    }

    /// Opens the finished file like Photos does. In HDR it must not be darker than without the layer.
    func isGood(in photo: Data) -> Bool {
        func level(_ options: [CIImageOption: Any]) -> Float? {
            guard let image = CIImage(data: photo, options: options), image.extent.width > 0 else { return nil }
            var pixel = [Float](repeating: 0, count: 4)
            CIContext(options: [.useSoftwareRenderer: usesProcessor]).render(image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)]),
                               toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf,
                               colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
            return pixel[1]
        }
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil),
              CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil,
              let plain = level([:]), let bright = level([.expandToHDR: true]) else { return false }
        return bright >= plain * 0.95
    }
}
