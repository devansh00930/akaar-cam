// The green look and the flat log photo: known colours in, the colours of tools/green_look.py out.
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let colours: [SIMD3<Float>] = [[0.35, 0.62, 0.10], [0.20, 0.40, 0.08], [0.93, 0.66, 0.84], [0.95, 0.68, 0.20], [0.5, 0.5, 0.5], [0.15, 0.15, 0.15],
                               [0.8, 0.6, 0.48], [0.55, 0.3, 0.22], [0.45, 0.62, 0.85], [0.95, 0.95, 0.95], [0.6, 0.8, 0.2], [0.75, 0.2, 0.2]]
let looked: [SIMD3<Float>] = [[0.18, 0.378, 0.175], [0.087, 0.225, 0.101], [0.726, 0.444, 0.636], [0.753, 0.452, 0.0], [0.345, 0.335, 0.347], [0.103, 0.099, 0.11],
                              [0.579, 0.392, 0.288], [0.415, 0.191, 0.129], [0.298, 0.424, 0.63], [0.841, 0.823, 0.834], [0.359, 0.545, 0.261], [0.6, 0.0, 0.07]]
let logged: [SIMD3<Float>] = [[0.486, 0.557, 0.325], [0.373, 0.446, 0.254], [0.649, 0.591, 0.642], [0.651, 0.597, 0.397], [0.509, 0.509, 0.509], [0.258, 0.258, 0.258],
                              [0.608, 0.563, 0.508], [0.495, 0.404, 0.338], [0.527, 0.562, 0.643], [0.68, 0.68, 0.68], [0.583, 0.628, 0.406], [0.564, 0.376, 0.326]]
let space = CGColorSpace(name: CGColorSpace.sRGB)!, context = CIContext()

struct Pack: Decodable { struct Item: Decodable { let id: String; let offset: Int }; let size: Int; let looks: [Item] }
let pack = try JSONDecoder().decode(Pack.self, from: Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.json")))
guard let item = pack.looks.first(where: { $0.id == "akaar.lush-green" }) else { print("error: no green look"); exit(1) }
let table = LUTTable.packed(size: pack.size, data: try Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.bin")), offset: item.offset)

/// 12 patches of 100 points, as a photo that is turned like those of the phone.
func photo(_ gain: Float = 1, turn: Int = 6) -> Data {
    var bytes = [UInt8](repeating: 255, count: 400 * 300 * 4)
    for y in 0..<300 { for x in 0..<400 { let c = colours[y / 100 * 4 + x / 100] * gain * 255 + 0.5; for k in 0..<3 { bytes[(y * 400 + x) * 4 + k] = UInt8(c[k]) } } }
    let image = CGImage(width: 400, height: 300, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 1600, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let data = NSMutableData(), d = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, image, [kCGImagePropertyOrientation: turn] as CFDictionary)
    CGImageDestinationFinalize(d)
    return data as Data
}
/// The patches of an upright result.
func read(_ data: Data?) -> [SIMD3<Float>] {
    guard let data, let image = CIImage(data: data), image.extent.width == 300 else { print("error: no picture or not upright"); exit(1) }
    var v = [Float](repeating: 0, count: 300 * 400 * 4)
    context.render(image, toBitmap: &v, rowBytes: 300 * 16, bounds: image.extent, format: .RGBAf, colorSpace: space)
    return (0..<12).map { n in
        let x = 299 - (n / 4 * 100 + 50), y = n % 4 * 100 + 50, i = (y * 300 + x) * 4
        return SIMD3(v[i], v[i + 1], v[i + 2])
    }
}
func check(_ name: String, _ got: [SIMD3<Float>], _ wanted: [SIMD3<Float>], _ limit: Float) {
    let worst = zip(got, wanted).map { let d = $0 - $1; return max(abs(d.x), abs(d.y), abs(d.z)) }.max()!
    for (i, pair) in zip(got, wanted).enumerated() where worst > limit { print("  ", colours[i], "got", pair.0, "wanted", pair.1) }
    print("LOOK TEST", name, "worst", worst, worst <= limit ? "OK" : "error")
}
check("green", read(PhotoGrader.grade(photo(), table: table, strength: 1)), looked, 0.04)
check("log", read(LogPhoto.flat(from: photo())), logged, 0.012)
check("log preview", LogPhoto.preview.apply(to: colours.map { ThumbnailScene.normalToLog($0) }), logged, 0.03)
// A dark photo becomes brighter first, a bright one does not.
var effects = PhotoEffects()
effects.adapts = true
let dark = photo(0.5), plain = read(PhotoGrader.grade(dark, table: table, strength: 1)), helped = read(PhotoGrader.grade(dark, table: table, strength: 1, effects: effects))
print("LOOK TEST grey in a dark photo", plain[4].y, "->", helped[4].y, helped[4].y > plain[4].y * 1.3 && helped[4].y < 0.5 ? "OK" : "error")
// A pot on a grey floor: little green, so the floor stays grey and the sunlight white.
let before = colours, grey = SIMD3<Float>(repeating: 0.55), white = SIMD3<Float>(repeating: 0.95)
func floorPhoto() -> Data {
    let set: [SIMD3<Float>] = [grey, grey, white, grey, before[0], grey, grey, white, grey, grey * 0.6, grey * 0.6, grey]
    var bytes = [UInt8](repeating: 255, count: 400 * 300 * 4)
    for y in 0..<300 { for x in 0..<400 { let c = set[y / 100 * 4 + x / 100] * 255 + 0.5; for k in 0..<3 { bytes[(y * 400 + x) * 4 + k] = UInt8(c[k]) } } }
    let image = CGImage(width: 400, height: 300, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 1600, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let data = NSMutableData(), d = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
    CGImageDestinationFinalize(d)
    return data as Data
}
effects.vignette = PhotoEffects.greenVignette
let floor = read(PhotoGrader.grade(floorPhoto(), table: table, strength: 1, effects: effects)), full = read(PhotoGrader.grade(floorPhoto(), table: table, strength: 1))
print("LOOK TEST floor grey", floor[5], "was", full[5], "white", floor[2], "was", full[2], "leaf", floor[4],
      floor[2].min() > 0.82 && abs(floor[5].x - floor[5].z) < 0.03 && floor[5].y > full[5].y && floor[4].y > floor[4].x * 1.3 ? "OK" : "error")
// Selfies are mirrored through the direction in the file. They have to come out like that, with the right place for every colour.
func places(_ image: CIImage) -> [SIMD3<Float>] {
    let e = image.extent, w = Int(e.width), h = Int(e.height)
    var v = [Float](repeating: 0, count: w * h * 4)
    context.render(image, toBitmap: &v, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: space)
    var out: [SIMD3<Float>] = []
    for y in stride(from: 50, to: h, by: 100) { for x in stride(from: 50, to: w, by: 100) { let i = (y * w + x) * 4; out.append(SIMD3(v[i], v[i + 1], v[i + 2])) } }
    return out
}
for turn in [5, 7, 2, 4] {
    let data = photo(turn: turn), wanted = places(CIImage(data: data, options: [.applyOrientationProperty: true])!)
    guard let plain = PhotoGrader.grade(data, table: nil, strength: 1), let log = LogPhoto.flat(from: data) else { print("LOOK TEST error mirrored", turn); continue }
    let a = places(CIImage(data: plain)!), b = places(CIImage(data: log)!)
    let worst = a.count == wanted.count ? zip(a, wanted).map { let d = $0 - $1; return max(abs(d.x), abs(d.y), abs(d.z)) }.max()! : 9
    // Log is flat, so only the order of the colours is compared there.
    let same = b.count == wanted.count && zip(b, wanted).allSatisfy { got, c in
        let far: [Float] = colours.map { (k: SIMD3<Float>) -> Float in let d = k - c; return (d * d).sum() }
        let i = far.firstIndex(of: far.min()!)!
        let d = got - logged[i]
        return max(abs(d.x), abs(d.y), abs(d.z)) < 0.03
    }
    print("LOOK TEST mirrored", turn, worst, same, worst < 0.04 && same ? "OK" : "error")
}
