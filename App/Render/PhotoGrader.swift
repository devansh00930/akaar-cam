import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Applies a LUT to a finished photo at full size.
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

    static func grade(_ photo: Data, table: LUTTable, strength: Float) -> Data? {
        autoreleasepool {
            guard let image = CIImage(data: photo, options: [.applyOrientationProperty: true]),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
            let values = cube(for: table, strength: strength)
            let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
            filter.setValue(cubeSize, forKey: "inputCubeDimension")
            filter.setValue(data, forKey: "inputCubeData")
            filter.setValue(space, forKey: "inputColorSpace")
            filter.setValue(image, forKey: kCIInputImageKey)
            guard let output = filter.outputImage,
                  let rendered = context.createCGImage(output, from: image.extent, format: .RGBA8, colorSpace: space),
                  let picture = opaque(rendered, space: space) else { return nil }
            return write(picture, properties: cleaned(image.properties))
        }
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
