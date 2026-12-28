// Runs the photo grading on the build machine with a photo that carries iPhone-style notes.
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum FrameProcessor { static func usesBT601(_ buffer: CVPixelBuffer) -> Bool { false } }

func fail(_ text: String) -> Never { print("error: \(text)"); exit(1) }

/// 1200 x 900 test photo stored sideways, like the iPhone does in portrait.
func testPhoto() -> Data {
    let w = 1200, h = 900
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 0.75, green: 0.55, blue: 0.42, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.7, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
    let data = NSMutableData()
    let d = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, ctx.makeImage()!, [
        kCGImagePropertyOrientation: 6,
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [64]],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFOrientation: 6],
        kCGImagePropertyMakerAppleDictionary: ["33": 0.8, "48": 0.01]
    ] as CFDictionary)
    if !CGImageDestinationFinalize(d) { fail("could not make the test photo") }
    return data as Data
}

func describe(_ name: String, _ data: Data) -> (CGImage, [String: Any], [Double]) {
    let source = CGImageSourceCreateWithData(data as CFData, nil)!
    let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [String: Any]
    let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)!
    var px = [UInt8](repeating: 0, count: 4)
    let c = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let aux = [kCGImageAuxiliaryDataTypeHDRGainMap].filter { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil }.count
    print(name, "| size", image.width, image.height, "| alpha", image.alphaInfo.rawValue, "HasAlpha", p["HasAlpha"] ?? "-",
          "| orientation", p["Orientation"] ?? "-", "| maker notes", p["{MakerApple}"] ?? "none", "| gain map", aux, "| mean", px, "| bytes", data.count)
    return (image, p, px.map(Double.init))
}

let photo = testPhoto()
_ = describe("original", photo)
let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.json"))) as! [String: Any]
let bin = try Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.bin"))
let natural = (json["looks"] as! [[String: Any]]).first { $0["id"] as? String == "clean.natural" }!
let table = LUTTable.packed(size: 33, data: bin, offset: natural["offset"] as! Int)

// What build 3 did, for comparison
let old = CIImage(data: photo, options: [.applyOrientationProperty: true])!
var oldProperties = old.properties; oldProperties["Orientation"] = 1
if let data = CIContext().heifRepresentation(of: old.settingProperties(oldProperties), format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:]) { _ = describe("build 3 ", data) }

guard let graded = PhotoGrader.grade(photo, table: table, strength: 1) else { fail("grading returned nothing") }
let (image, p, mean) = describe("new     ", graded)
if image.width != 900 || image.height != 1200 { fail("wrong size or rotation") }
if p["HasAlpha"] as? Bool == true { fail("photo has transparency") }
if p["{MakerApple}"] != nil { fail("private notes are still there") }
if (p["Orientation"] as? Int ?? 1) != 1 { fail("photo would be rotated twice") }
if abs(mean[0] - 121) > 14 || abs(mean[1] - 121) > 14 || abs(mean[2] - 143) > 14 { fail("colours are wrong: \(mean)") }
print("Photo grading OK")
