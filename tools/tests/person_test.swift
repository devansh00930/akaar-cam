// Runs the person mask and the photo edits on the build machine. The photo is a NASA portrait (public domain).
import CoreImage
import CoreVideo
import Foundation
import ImageIO

enum FrameProcessor { static func usesBT601(_ buffer: CVPixelBuffer) -> Bool { false } }

let context = CIContext()
let photo = CIImage(contentsOf: URL(fileURLWithPath: "tools/tests/person.jpg"))!
let folder = URL(fileURLWithPath: "build/test")

/// The camera picture as the sensor gives it when `angle` turns it upright.
func sensorFrame(angle: Int, format: OSType) -> CVPixelBuffer {
    let turned = photo.oriented(angle == 90 ? .left : angle == 270 ? .right : angle == 180 ? .down : .up)
    let image = turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, Int(image.extent.width), Int(image.extent.height), format,
                        [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
    context.render(image, to: buffer!)
    return buffer!
}

/// Same as maskPoint in Shaders.txt
func maskPoint(_ x: Double, _ y: Double, _ turn: Int) -> (Double, Double) {
    switch turn {
    case 0: return (x, y)
    case 1: return (1 - y, x)
    case 2: return (1 - x, 1 - y)
    default: return (y, 1 - x)
    }
}

var bad = false
for angle in [0, 90, 180, 270] {
    for format in [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange] {
        let buffer = sensorFrame(angle: angle, format: format)
        let finder = PersonMask()
        let began = Date()
        guard let result = finder.find(in: buffer, angle: angle) else { print("error: no mask at \(angle)"); bad = true; continue }
        // Upright points: the face is a person, the top left corner is not.
        func value(_ ux: Double, _ uy: Double) -> Int {
            // upright -> sensor, the way back from maskPoint
            let sensor: (Double, Double)
            switch angle {
            case 90: sensor = (uy, 1 - ux)
            case 180: sensor = (1 - ux, 1 - uy)
            case 270: sensor = (1 - uy, ux)
            default: sensor = (ux, uy)
            }
            let m = maskPoint(sensor.0, sensor.1, result.turn)
            return Int(result.bytes[Int(m.1 * Double(result.height - 1)) * result.width + Int(m.0 * Double(result.width - 1))])
        }
        let face = value(0.38, 0.22), corner = value(0.04, 0.04)
        print("angle", angle, format == kCVPixelFormatType_32BGRA ? "8 bit" : "10 bit", "| mask", result.width, "x", result.height,
              "| coverage", result.coverage, "| face", face, "corner", corner, String(format: "| %.0f ms", Date().timeIntervalSince(began) * 1000))
        if face < 200 || corner > 60 { bad = true }
    }
}

let data = context.jpegRepresentation(of: photo, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])!
let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.json"))) as! [String: Any]
let bin = try Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.bin"))
let natural = (json["looks"] as! [[String: Any]]).first { $0["id"] as? String == "clean.natural" }!
let base = LUTTable.packed(size: 33, data: bin, offset: natural["offset"] as! Int)
var edits = Edits()
edits[.saturation] = 0.5
edits[.shadows] = 0.6
let jobs: [(String, LUTTable?, PhotoEffects)] = [
    ("blur", nil, PhotoEffects(sharpen: 0, vignette: 0, blur: 0.7)),
    ("vignette", nil, PhotoEffects(sharpen: 0.6, vignette: 0.8, blur: 0)),
    ("edits", edits.combined(with: base, strength: 1), PhotoEffects(sharpen: 0, vignette: 0, blur: 0.5))
]
for (name, table, effects) in jobs {
    guard let result = PhotoGrader.grade(data, table: table, strength: 1, effects: effects), let image = CIImage(data: result),
          let small = context.jpegRepresentation(of: image.transformed(by: CGAffineTransform(scaleX: 0.6, y: 0.6)),
                                                 colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:]) else {
        print("error: \(name) failed"); bad = true; continue
    }
    // The outermost pixels must look like the original, without dark or coloured lines.
    func column(_ image: CIImage, _ x: CGFloat) -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let strip = image.cropped(to: CGRect(x: image.extent.minX + x, y: image.extent.minY + 700, width: 1, height: 200))
        context.render(strip.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: strip.extent)]),
                       toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return pixel.map(Int.init)
    }
    print(name, "| size", image.extent.width, image.extent.height, "| left edge before", column(photo, 0), "after", column(image, 0), column(image, 4))
    try small.write(to: folder.appendingPathComponent("person_\(name).jpg"))
}
print(bad ? "PERSON TEST FAILED" : "PERSON TEST OK")
