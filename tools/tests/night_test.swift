import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Makes a dark scene with lamps, takes shaky and grainy photos of it, and checks what NightStack makes of them.
var failed = false
func fail(_ text: String) { print("error: NIGHT", text); failed = true }
struct Random { var s: UInt64; mutating func next() -> Float { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Float(s >> 40) / Float(1 << 24) } }
func bell(_ r: inout Random) -> Float { (-2 * logf(max(r.next(), 1e-7))).squareRoot() * cosf(2 * .pi * r.next()) }

for (wanted, rest) in [(Float(20), false), (30, false), (80, false), (400, false), (3000, false), (80, true), (400, true)] {
    for hand in [0.12, 0.06] {
        guard let p = NightPlan(wanted: wanted, hand: hand, isResting: rest, iso: 55...12768, seconds: 0.00002...1, most: 4) else { fail("no plan"); continue }
        print("NIGHT plan", p.note)
        let short = Float(p.shortSeconds) * p.shortISO
        if p.light > wanted * 1.01 || p.seconds > hand * (rest ? 4 : 1) + 0.001 || short > p.light * 0.4 || short < p.light * 0.04 { fail("plan") }
    }
}

let w = 4032, h = 3024
let space = CGColorSpace(name: CGColorSpace.displayP3)!, context = CIContext()
// The scene in light, somewhat larger than the photos.
let sw = w + 200, sh = h + 200
var scene = [SIMD3<Float>](repeating: .zero, count: sw * sh)
do {
    let image = CIImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))!
    let k = max(CGFloat(sw) / image.extent.width, CGFloat(sh) / image.extent.height)
    let big = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k])
    var v = [SIMD4<Float>](repeating: .zero, count: sw * sh)
    context.render(big, toBitmap: &v, rowBytes: sw * 16, bounds: CGRect(x: 0, y: 0, width: sw, height: sh), format: .RGBAf, colorSpace: space)
    for i in scene.indices {
        let c = v[i], x = i % sw, y = i / sw
        var l = SIMD3(NightStack.light(c.x), NightStack.light(c.y), NightStack.light(c.z)) * SIMD3(0.16, 0.13, 0.10)
        // Two lamps, much brighter than white, with a word of small dark stripes in one
        let a = hypotf(Float(x) - 900, Float(y) - 800), b = hypotf(Float(x) - 3000, Float(y) - 1300)
        l += SIMD3(1, 0.75, 0.4) * 0.5 * expf(-a * a / 90000)
        if a < 90 { l = SIMD3(7, 5, 2.6) * ((x / 15) % 2 == 0 ? 1 : 0.45) }
        if b < 50 { l = SIMD3(1.5, 6, 3) }
        scene[i] = l
    }
}
/// A photo of it. `light` 1 is the long one.
func photo(_ n: Int, light: Float, shift: SIMD2<Float>, angle: Float, grain: Float, still: Bool = false) -> NightFrame {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &made)
    let buffer = made!
    CVPixelBufferLockBaseAddress(buffer, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self), c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    let rowY = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), rowC = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let sine = sinf(angle), cosine = cosf(angle)
    DispatchQueue.concurrentPerform(iterations: h / 2) { half in
        var random = Random(s: UInt64(n * 100_003 + half * 7919 + 12345))
        for _ in 0..<8 { _ = random.next() }
        var sum = [SIMD2<Float>](repeating: .zero, count: w / 2)
        for row in [2 * half, 2 * half + 1] {
            for x in 0..<w {
                let px = Float(x) - Float(w) / 2, py = Float(row) - Float(h) / 2
                let u = px * cosine - py * sine + Float(sw) / 2 + shift.x, v = px * sine + py * cosine + Float(sh) / 2 + shift.y
                let i = min(max(Int(u), 0), sw - 2), j = min(max(Int(v), 0), sh - 2), fx = u - Float(i), fy = v - Float(j)
                let at = j * sw + i, below = at + sw
                let high: SIMD3<Float> = scene[at] + (scene[at + 1] - scene[at]) * fx
                let low: SIMD3<Float> = scene[below] + (scene[below + 1] - scene[below]) * fx
                var l: SIMD3<Float> = high + (low - high) * fy
                // Somebody walks through the picture.
                let walker = Float(2000 + n * 90)
                if !still, abs(Float(x) - walker) < 110, row > 1500, row < 2500 { l = SIMD3(0.10, 0.02, 0.02) }
                l *= light
                // The iPhone makes dark parts brighter than the plain curve.
                func noisy(_ v: Float) -> Float { powf(NightStack.shown(min(max(v + bell(&random) * (v * 0.0016 + 0.000012).squareRoot() * grain, 0), 1)), 0.8) }
                let r = noisy(l.x), g = noisy(l.y), b = noisy(l.z), luma = 0.299 * r + 0.587 * g + 0.114 * b
                y[row * rowY + x] = UInt8(min(max(luma * 255 + 0.5, 0), 255))
                sum[x / 2] += SIMD2((b - luma) / 1.772, (r - luma) / 1.402) * 0.25
            }
        }
        for x in 0..<(w / 2) {
            c[half * rowC + 2 * x] = UInt8(min(max(sum[x].x * 255 + 128.5, 0), 255))
            c[half * rowC + 2 * x + 1] = UInt8(min(max(sum[x].y * 255 + 128.5, 0), 255))
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return NightFrame(buffer, light: light * 100)!
}
func pixels(_ r: NightStack.Result) -> [SIMD3<Float>] {
    r.pixels.withUnsafeBytes { $0.bindMemory(to: SIMD4<UInt16>.self).map { SIMD3(Float($0.x), Float($0.y), Float($0.z)) / 65535 } }
}
func picture(_ v: [SIMD3<Float>]) -> CIImage {
    let bytes = v.map { c in SIMD4<UInt8>(UInt8(min(max(c.x, 0), 1) * 255), UInt8(min(max(c.y, 0), 1) * 255), UInt8(min(max(c.z, 0), 1) * 255), 255) }
    return CIImage(bitmapData: bytes.withUnsafeBytes { Data($0) }, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: space)
}
func save(_ parts: [(CIImage, CGRect)], _ name: String) {
    var all = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1410, height: 1060))
    for (i, p) in parts.enumerated() {
        let k = 700 / p.1.width
        let part = p.0.cropped(to: p.1).transformed(by: CGAffineTransform(translationX: -p.1.minX, y: -p.1.minY)).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k])
        all = part.transformed(by: CGAffineTransform(translationX: CGFloat(i % 2) * 710, y: 530 * CGFloat(1 - i / 2))).composited(over: all)
    }
    try! context.writeJPEGRepresentation(of: all.cropped(to: CGRect(x: 0, y: 0, width: 1410, height: 1060)), to: URL(fileURLWithPath: "build/test/person_\(name).jpg"), colorSpace: space,
                                         options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.75])
}

let moves: [(SIMD2<Float>, Float)] = [(SIMD2(0, 0), 0), (SIMD2(7.3, -4.6), 0.0006), (SIMD2(15.2, 3.4), -0.0011), (SIMD2(-11.7, 20.1), 0.002), (SIMD2(28.5, -17.2), 0.0026), (SIMD2(-33.1, 9.8), -0.0031)]
let long = moves.enumerated().map { photo($0.offset, light: 1, shift: $0.element.0, angle: $0.element.1, grain: 1.6) }
let short = [photo(6, light: 0.1, shift: SIMD2(-20, 14), angle: 0.001, grain: 1.6), photo(7, light: 0.1, shift: SIMD2(12, 25), angle: -0.0015, grain: 1.6)]
print("NIGHT photos made")
var began = Date()
guard let result = NightStack.merge(long + short, wanted: 150) else { fail("nothing came back"); exit(1) }
print("NIGHT merge took", String(format: "%.1f s,", Date().timeIntervalSince(began)), result.note, "reference", result.reference)
let made = pixels(result)

// The same without grain and movement, and one single photo made as bright. The reference may be any of the first four.
let (shift, angle) = moves[result.reference]
let clean = pixels(NightStack.merge([photo(result.reference, light: 1, shift: shift, angle: angle, grain: 0), photo(result.reference, light: 1, shift: shift, angle: angle, grain: 0),
                                     photo(result.reference, light: 0.1, shift: shift, angle: angle, grain: 0)], wanted: 150)!)
let single = pixels(NightStack.merge([long[result.reference], long[result.reference]], wanted: 150)!)
func error(_ a: [SIMD3<Float>], _ r: CGRect) -> Float {
    var sum: Float = 0, n: Float = 0
    for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { let d = a[y * w + x] - clean[y * w + x]; sum += (d * d).sum() / 3; n += 1 } }
    return (sum / n).squareRoot()
}
let still = CGRect(x: 2600, y: 400, width: 900, height: 700), walked = CGRect(x: 1800, y: 1600, width: 900, height: 800), lamp = CGRect(x: 740, y: 640, width: 120, height: 120)
print("NIGHT error still", error(made, still), "single", error(single, still), "| walker", error(made, walked), "single", error(single, walked))
if error(made, still) > error(single, still) * 0.75 { fail("not cleaner than one photo") }
// Average colour of small squares: grain does not change it, a ghost does.
var ghosts = 0, squares = 0, worst: Float = 0
for y in stride(from: Int(walked.minY), to: Int(walked.maxY), by: 20) {
    for x in stride(from: Int(walked.minX), to: Int(walked.maxX), by: 20) {
        var d = SIMD3<Float>.zero
        for j in y..<y + 20 { for i in x..<x + 20 { d += made[j * w + i] - clean[j * w + i] } }
        let most = max(abs(d.x), abs(d.y), abs(d.z)) / 400
        worst = max(worst, most)
        squares += 1
        if most > 0.05 { ghosts += 1 }
    }
}
print("NIGHT ghosts", ghosts, "of", squares, "worst", worst)
if ghosts > squares / 200 { fail("a ghost where something moved") }
began = Date()
if let file = result.file(properties: [kCGImagePropertyOrientation as String: 6, kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifISOSpeedRatings as String: [1600]]], context: context),
   let source = CGImageSourceCreateWithData(file as CFData, nil), let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
    print("NIGHT file", file.count / 1000, "kB", CGImageSourceGetType(source) ?? "?" as CFString, p[kCGImagePropertyDepth as String] ?? "?", p[kCGImagePropertyOrientation as String] ?? "?", p[kCGImagePropertyPixelWidth as String] ?? "?",
          (p[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifISOSpeedRatings as String] ?? "no ISO", String(format: "%.1f s", Date().timeIntervalSince(began)))
    if p[kCGImagePropertyOrientation as String] as? Int != 6 { fail("the file has lost its direction") }
} else { fail("no file") }
// The stripes in the lamp must be visible.
func spread(_ a: [SIMD3<Float>]) -> Float {
    var v: [Float] = []
    for y in 680..<720 { for x in 760..<850 { v.append(a[y * w + x].y) } }
    let m = v.reduce(0, +) / Float(v.count)
    return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Float(v.count)).squareRoot()
}
print("NIGHT lamp stripes", spread(made), "without the dark photos", spread(single))
if spread(made) < 0.02 { fail("the lamp is burnt out") }
// Around it there must be no ring of grain.
for (name, all) in [("made", made), ("single", single)] {
    var grain: [Float] = []
    for r in [105, 125, 150, 180, 220] {
        var sum: Float = 0, n: Float = 0
        for k in 0..<720 {
            let t = Float(k) * .pi / 360, i = (700 + Int(Float(r) * sinf(t))) * w + 800 + Int(Float(r) * cosf(t))
            let d = all[i] - (all[i - 2] + all[i + 2]) * 0.5
            sum += (d * d).sum(); n += 1
        }
        grain.append((sum / n).squareRoot())
    }
    print("NIGHT grain around the lamp", name, grain)
    if name == "made", grain.max()! > 0.03 { fail("a ring of grain around the lamp") }
}
func flipped(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height) }
let a = picture(single), b = picture(made)
save([(a, a.extent), (b, b.extent), (a, flipped(CGRect(x: 2700, y: 400, width: 600, height: 440))), (b, flipped(CGRect(x: 2700, y: 400, width: 600, height: 440)))], "night_1")
save([(a, flipped(CGRect(x: 1700, y: 1500, width: 800, height: 590))), (b, flipped(CGRect(x: 1700, y: 1500, width: 800, height: 590))),
      (a, flipped(CGRect(x: 500, y: 450, width: 800, height: 590))), (b, flipped(CGRect(x: 500, y: 450, width: 800, height: 590)))], "night_2")
print(failed ? "NIGHT FAILED" : "NIGHT TEST OK")
