import CoreGraphics
import CoreImage
import Foundation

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
        guard let image = CIImage(data: photo, options: [.applyOrientationProperty: true]),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
        let values = cube(for: table, strength: strength)
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        filter.setValue(cubeSize, forKey: "inputCubeDimension")
        filter.setValue(data, forKey: "inputCubeData")
        filter.setValue(space, forKey: "inputColorSpace")
        filter.setValue(image, forKey: kCIInputImageKey)
        guard let output = filter.outputImage else { return nil }
        // The pixels are upright now, so the old rotation tag must not be used again.
        var properties = image.properties
        properties["Orientation"] = 1
        return context.heifRepresentation(of: output.settingProperties(properties), format: .RGBA8,
                                          colorSpace: space, options: [:])
    }
}
