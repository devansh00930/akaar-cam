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

    var isEmpty: Bool { sharpen == 0 && vignette == 0 && blur == 0 }
}

/// Applies a LUT and edits to a finished photo at full size.
enum PhotoGrader {
    static let cubeSize = 48
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// A cube that takes a normal photo colour and returns the graded one (RGBA floats, red fastest).
    static func cube(for table: LUTTable, strength: Float) -> [Float] {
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
        let graded = table.apply(to: normal.map { ThumbnailScene.normalToLog($0) })
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 4)
        for (before, after) in zip(normal, graded) {
            let color = before + (after - before) * strength
            values += [color.x, color.y, color.z, 1]
        }
        return values
    }

    static func grade(_ photo: Data, table: LUTTable?, strength: Float, effects: PhotoEffects = PhotoEffects()) -> Data? {
        autoreleasepool {
            guard let image = CIImage(data: photo, options: [.applyOrientationProperty: true]),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var output = image
            if effects.blur > 0 { output = blurBackground(output, amount: effects.blur) }
            if effects.sharpen > 0 {
                output = output.applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.9 * effects.sharpen,
                                                                                 "inputRadius": 2.0])
            }
            if effects.vignette > 0 { output = darkenEdges(output, amount: effects.vignette) }
            if let table {
                guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
                let values = cube(for: table, strength: strength)
                let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
                filter.setValue(cubeSize, forKey: "inputCubeDimension")
                filter.setValue(data, forKey: "inputCubeData")
                filter.setValue(space, forKey: "inputColorSpace")
                filter.setValue(output, forKey: kCIInputImageKey)
                guard let graded = filter.outputImage else { return nil }
                output = graded
            }
            guard let rendered = context.createCGImage(output, from: image.extent, format: .RGBA8, colorSpace: space),
                  let picture = opaque(rendered, space: space) else { return nil }
            return write(picture, properties: cleaned(image.properties))
        }
    }

    /// Blurs everything behind a person. A photo without a person stays as it is.
    private static func blurBackground(_ image: CIImage, amount: Float) -> CIImage {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        guard (try? VNImageRequestHandler(ciImage: image).perform([request])) != nil,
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

    /// The same pixels without a transparency channel.
    private static func opaque(_ image: CGImage, space: CGColorSpace) -> CGImage? {
        guard let provider = image.dataProvider else { return nil }
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: image.bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Keeps camera details, date and place. Apple's private notes describe the HDR layer of the
    /// original photo. That layer is gone after grading, and Photos shows a black picture if the notes stay.
    private static func cleaned(_ all: [String: Any]) -> [String: Any] {
        var kept: [String: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] {
            kept[key as String] = all[key as String]
        }
        // The pixels are upright now, so the old rotation must not be used again.
        if var tiff = kept[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            kept[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        kept[kCGImagePropertyOrientation as String] = 1
        kept[kCGImageDestinationLossyCompressionQuality as String] = 0.92
        return kept
    }

    private static func write(_ image: CGImage, properties: [String: Any]) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
