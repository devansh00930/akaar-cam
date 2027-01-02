// Runs the photo AI on the build machine: models, understanding, size, colours, text and speed.
import CoreGraphics
import CoreImage
import CoreML
import Foundation
import ImageIO
import UniformTypeIdentifiers

setbuf(stdout, nil)
func fail(_ text: String) { print("error: AI TEST \(text)") }

let context = CIContext()
let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
let processor = try FrameProcessor()
AIFinisher.units = .cpuOnly        // the build machine has no Neural Engine
let finisher = AIFinisher(fixer: try PhotoFixer(processor: processor, usesProcessor: true))

// The colour model must say the same as the original one: 1.3106 0.8493 -1.2105
var ramp: [SIMD3<Float>] = []
for y in 0..<256 { for x in 0..<256 { ramp.append(SIMD3(Float(x), Float(y), Float((x + y) / 2)) / 255) } }
let weights = try finisher.toneWeights(ramp)
print("AI TEST tone weights", weights)
if zip(weights, [1.3106, 0.8493, -1.2105] as [Float]).contains(where: { abs($0 - $1) > 0.03 }) { fail("tone weights are wrong") }

func jpeg(_ image: CIImage, _ properties: [String: Any] = [:]) -> Data {
    let data = NSMutableData()
    let d = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: p3)!, properties as CFDictionary)
    CGImageDestinationFinalize(d)
    return data as Data
}

func average(_ image: CIImage, _ part: CGRect) -> SIMD3<Float> {
    var v = [Float](repeating: 0, count: 4)
    context.render(image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: part)]), toBitmap: &v, rowBytes: 16,
                   bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: p3)
    return SIMD3(v[0], v[1], v[2])
}

func moved(_ image: CIImage) -> CIImage { image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)) }

/// Before left, after right, and a close look below.
func sheet(_ before: CIImage, _ after: CIImage, _ name: String) {
    let a = before.transformed(by: CGAffineTransform(scaleX: after.extent.width / before.extent.width, y: after.extent.height / before.extent.height))
    let k = 640 / after.extent.width, h = after.extent.height * k
    let whole = [a, after].enumerated().map { i, p in moved(p.transformed(by: CGAffineTransform(scaleX: k, y: k))).transformed(by: CGAffineTransform(translationX: CGFloat(i) * 650, y: 490)) }
    let e = after.extent
    let close = [a, after].enumerated().map { i, p in
        moved(p.cropped(to: CGRect(x: e.midX - 320, y: e.midY - 240, width: 640, height: 480))).transformed(by: CGAffineTransform(translationX: CGFloat(i) * 650, y: 0))
    }
    let all = (whole + close).reduce(CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1290, height: 490 + h))) { $1.composited(over: $0) }
    try? FileManager.default.createDirectory(atPath: "build/test", withIntermediateDirectories: true)
    try? context.writeJPEGRepresentation(of: all, to: URL(fileURLWithPath: "build/test/person_\(name).jpg"), colorSpace: p3,
                                         options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.82])
}

@discardableResult
func run(_ name: String, _ photo: Data, fix: LensFix = LensFix(), plantLook: LUTTable? = nil) throws -> (CIImage, AIFinisher.Result)? {
    let before = moved(CIImage(data: photo, options: [.applyOrientationProperty: true])!)
    let began = Date()
    let result = try finisher.finish(photo, fix: fix, table: nil, effects: PhotoEffects(), plantLook: plantLook)
    let after = CIImage(data: result.data, options: [.applyOrientationProperty: true])!
    print("AI TEST \(name): \(result.summary) | \(result.insight.labels.joined(separator: " ")) | \(result.insight.faces.count) faces, \(result.insight.text.count) text |",
          Int(after.extent.width), Int(after.extent.height), String(format: "%.1f s, %.1f MB", Date().timeIntervalSince(began), Double(result.data.count) / 1e6))
    if after.extent.width != before.extent.width * 2 || after.extent.height != before.extent.height * 2 { fail("\(name) has the wrong size") }
    // The same picture at the same place: light may change, but not by much, and nothing may be turned.
    for (x, y) in [(0.1, 0.1), (0.8, 0.1), (0.1, 0.8), (0.8, 0.8), (0.45, 0.45)] {
        let a = average(before, CGRect(x: before.extent.width * x, y: before.extent.height * y, width: 60, height: 60))
        let b = average(after, CGRect(x: after.extent.width * x, y: after.extent.height * y, width: 120, height: 120))
        if abs((a - b).sum() / 3) > 0.3 { fail("\(name) changed too much at \(x) \(y): \(a) \(b)") }
    }
    sheet(before, after, name)
    return (after, result)
}

// A photo of a person, stored sideways like the iPhone does
let person = CIImage(contentsOf: URL(fileURLWithPath: "tools/tests/person.jpg"))!
let turned = moved(person.oriented(.left))
if let (after, result) = try run("ai_1", jpeg(turned, [kCGImagePropertyOrientation as String: 6])) {
    if after.properties["Orientation"] as? Int ?? 1 != 1 { fail("the photo is still turned") }
    print("AI TEST person subject", result.insight.subject.rawValue)
}
for i in 1...3 {
    let url = URL(fileURLWithPath: "build/samples/\(i).jpg")
    guard let image = CIImage(contentsOf: url) else { continue }
    let e = image.extent
    let small = moved(image.cropped(to: CGRect(x: e.midX - 700, y: e.midY - 500, width: 1400, height: 1000)))
    try run("ai_\(i + 1)", jpeg(small))
}

// Haze: white light over the whole picture must go away, the picture must not get darker.
if let image = CIImage(contentsOf: URL(fileURLWithPath: "build/samples/1.jpg")) {
    let part = moved(image.cropped(to: CGRect(x: 300, y: 200, width: 1000, height: 750)))
    let hazy = part.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.75, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.75, z: 0, w: 0),
                                                                "inputBVector": CIVector(x: 0, y: 0, z: 0.75, w: 0), "inputBiasVector": CIVector(x: 0.09, y: 0.09, z: 0.1, w: 0)])
    if let (after, result) = try run("ai_5", jpeg(hazy)) {
        let a = average(hazy, hazy.extent), b = average(after, after.extent)
        print("AI TEST haze:", result.summary, "| before", a, "after", b)
        if !result.summary.contains("haze") { fail("the haze was not found") }
        if b.y < a.y * 0.75 { fail("the photo got too dark") }
    }
}

// Direct sun: a bright sky over a dark wall. The sky must get deeper and the shadows must stay open.
do {
    let sunCanvas = CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let sky = CGColor(colorSpace: p3, components: [0.74, 0.80, 0.84, 1] as [CGFloat])!
    let wall = CGColor(colorSpace: p3, components: [0.08, 0.07, 0.07, 1] as [CGFloat])!
    let brick = CGColor(colorSpace: p3, components: [0.14, 0.13, 0.12, 1] as [CGFloat])!
    sunCanvas.setFillColor(sky); sunCanvas.fill(CGRect(x: 0, y: 360, width: 1200, height: 540))
    sunCanvas.setFillColor(wall); sunCanvas.fill(CGRect(x: 0, y: 0, width: 1200, height: 360))
    for i in stride(from: 0, to: 1200, by: 80) {
        sunCanvas.setFillColor(brick); sunCanvas.fill(CGRect(x: i, y: 160, width: 40, height: 20))
    }
    sunCanvas.setFillColor(CGColor(colorSpace: p3, components: [1, 1, 1, 1] as [CGFloat])!)
    sunCanvas.fillEllipse(in: CGRect(x: 240, y: 690, width: 120, height: 120))
    let sunPhoto = CIImage(cgImage: sunCanvas.makeImage()!)
    let result = try finisher.finish(jpeg(sunPhoto), fix: LensFix(), table: nil, effects: PhotoEffects())
    let after = CIImage(data: result.data, options: [.applyOrientationProperty: true])!
    let skyBefore = average(sunPhoto, CGRect(x: 600, y: 600, width: 400, height: 200))
    let skyAfter = average(after, CGRect(x: 1200, y: 1200, width: 800, height: 400))
    let wallBefore = average(sunPhoto, CGRect(x: 600, y: 60, width: 400, height: 200))
    let wallAfter = average(after, CGRect(x: 1200, y: 120, width: 800, height: 400))
    print("AI TEST sun:", result.summary, "| sky", skyBefore, skyAfter, "| wall", wallBefore, wallAfter)
    if !result.summary.contains("sun") { fail("the sun was not found") }
    if skyAfter.y > skyBefore.y * 0.92 { fail("the sky was not held back") }
    if wallAfter.y < wallBefore.y * 0.75 { fail("the shadows got darkened") }
    sheet(moved(sunPhoto), after, "ai_sun")
}

// Text keeps its letters: the AI must leave it alone. And a grey ramp must have no seams between tiles.
let canvas = CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
for x in 0..<1200 { canvas.setFillColor(gray: 0.2 + 0.6 * CGFloat(x) / 1200, alpha: 1); canvas.fill(CGRect(x: x, y: 0, width: 1, height: 900)) }
let words = CTLineCreateWithAttributedString(NSAttributedString(string: "AKAAR CAM 2026", attributes: [
    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 90, nil)]))
canvas.textPosition = CGPoint(x: 200, y: 600)
CTLineDraw(words, canvas)
if let (after, result) = try run("ai_6", jpeg(CIImage(cgImage: canvas.makeImage()!))) {
    if result.insight.text.isEmpty { fail("the text was not found") }
    // Row in the lower part, without text
    var line = [SIMD4<Float>](repeating: .zero, count: 2400)
    context.render(after.applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: 6]), toBitmap: &line, rowBytes: 2400 * 16,
                   bounds: CGRect(x: 0, y: 300, width: 2400, height: 1), format: .RGBAf, colorSpace: p3)
    var worst: Float = 0
    for x in 40..<2360 { worst = max(worst, abs(line[x + 8].y - line[x - 8].y)) }
    print("AI TEST largest step in the ramp", worst)
    if worst > 0.035 { fail("there are seams between the tiles") }
}

// The last touch against the sun: glare over a wall goes, the sky gets deeper, and no light line at the roof.
do {
    let w = 2016, h = 1512
    var made = [SIMD4<UInt8>](repeating: .zero, count: w * h)
    func wall(_ x: Int, _ y: Int) -> Bool { y > 810 || (x > 1680 && y > 660) }
    for y in 0..<h {
        for x in 0..<w {
            let d = hypotf(Float(x) - 938, Float(y) - 592) / Float(w), glow = expf(-powf(d / 0.16, 2))
            var c = SIMD3<Float>(0.56, 0.62, 0.68) + SIMD3(0.30, 0.24, 0.10) * glow + Float(y) / Float(h) * 0.12
            if d < 0.036 { c = .one }
            if wall(x, y) {
                let isBrick = (y / 24) % 2 == 0 && (x / 60) % 3 != 0
                c = (isBrick ? SIMD3(0.13, 0.07, 0.05) : SIMD3(0.16, 0.15, 0.14)) + SIMD3(0.38, 0.35, 0.28) * expf(-powf(d / 0.24, 2)) + 0.02
            }
            if x % 1700 > 1696, y > 400 { c = SIMD3(0.2, 0.2, 0.2) }        // a pole in the sky
            made[y * w + x] = SIMD4(UInt8(min(c.x, 1) * 255), UInt8(min(c.y, 1) * 255), UInt8(min(c.z, 1) * 255), 255)
        }
    }
    func picture() -> CIImage {
        CIImage(bitmapData: made.withUnsafeBytes { Data($0) }, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: p3)
    }
    let before = picture()
    made.withUnsafeMutableBytes { bytes in
        let copy = Retouch.small(bytes.baseAddress!, width: w, height: h)
        guard let touch = Retouch.sun(copy.values, width: copy.width, height: copy.height) else { return fail("the sun was not found for the last touch") }
        print("AI TEST touch:", touch.note)
        let began = Date()
        touch.apply(to: bytes.baseAddress!, width: w, height: h)
        print("AI TEST touch took", Date().timeIntervalSince(began))
    }
    let after = picture()
    sheet(before, after, "touch")
    // Rows from the bottom
    func at(_ image: CIImage, _ x: CGFloat, _ y: CGFloat, _ s: CGFloat = 60) -> SIMD3<Float> { average(image, CGRect(x: x, y: CGFloat(h) - y - s, width: s, height: s)) }
    let glareBefore = at(before, 900, 880), glareAfter = at(after, 900, 880), cornerBefore = at(before, 1850, 1000), cornerAfter = at(after, 1850, 1000)
    let skyBefore = at(before, 100, 60), skyAfter = at(after, 100, 60), roofAfter = at(after, 400, 790, 12), nearRoof = at(after, 400, 740, 12)
    print("AI TEST touch: glare", glareBefore.y, glareAfter.y, "corner", cornerBefore.y, cornerAfter.y, "sky", skyBefore, skyAfter, "roof", roofAfter, nearRoof)
    let mortar = at(after, 1750, 1100, 12), disc = at(after, 920, 575, 30)
    print("AI TEST touch: grey wall", mortar, "sun", disc)
    if mortar.y > mortar.x + 0.07 || mortar.z > mortar.x + 0.08 { fail("the grey wall got a colour") }
    if disc.min() < 0.97 { fail("the sun is grey") }
    if glareAfter.y > glareBefore.y * 0.75 { fail("the glare stays") }
    if cornerAfter.y < cornerBefore.y * 0.95 { fail("the dark wall got darker") }
    if skyAfter.y > skyBefore.y * 0.9 || skyAfter.z - skyAfter.x < skyBefore.z - skyBefore.x { fail("the sky is not deeper") }
    if abs(roofAfter.y - nearRoof.y) > 0.06 { fail("a line at the roof") }
}

// Light and colour stay near the photo from the camera: no black shadows, no too strong colours.
func small(_ image: CIImage) -> [SIMD3<Float>] {
    let e = image.extent
    var v = [SIMD4<Float>](repeating: .zero, count: 96 * 72)
    context.render(moved(image).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 72 / e.height, kCIInputAspectRatioKey: (96 / e.width) / (72 / e.height)]),
                   toBitmap: &v, rowBytes: 96 * 16, bounds: CGRect(x: 0, y: 0, width: 96, height: 72), format: .RGBAf, colorSpace: p3)
    return v.map { SIMD3($0.x, $0.y, $0.z) }
}
for i in 1...5 {
    guard let image = CIImage(contentsOf: URL(fileURLWithPath: "build/samples/\(i).jpg")) else { continue }
    let result = try finisher.finish(jpeg(image), fix: LensFix(), table: nil, effects: PhotoEffects())
    let a = small(image), b = small(CIImage(data: result.data, options: [.applyOrientationProperty: true])!)
    func level(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
    func at(_ list: [SIMD3<Float>], _ p: Double) -> Float { list.map(level).sorted()[Int(Double(list.count - 1) * p)] }
    func colour(_ list: [SIMD3<Float>]) -> Float { list.map { c in let d = c - SIMD3(repeating: level(c)); return (d * d).sum().squareRoot() }.reduce(0, +) / Float(list.count) }
    let steps = [0.05, 0.25, 0.5, 0.75, 0.95].map { String(format: "%.2f>%.2f", at(a, $0), at(b, $0)) }.joined(separator: " ")
    print("AI TEST natural \(i): light", steps, String(format: "colour x %.2f", colour(b) / max(colour(a), 0.001)), result.summary)
    if at(b, 0.05) < at(a, 0.05) * 0.62 - 0.015 { fail("the shadows are too dark in \(i)") }
    if colour(b) > colour(a) * 1.3 { fail("the colours are too strong in \(i)") }
}

// The colour guard: white stays white, a pale sky does not get paler, dark places get no colour of their own.
do {
    let white = AIFinisher.natural(SIMD3(0.92, 0.92, 0.93), from: SIMD3(1, 1, 1)), sky = AIFinisher.natural(SIMD3(0.78, 0.82, 0.86), from: SIMD3(0.6, 0.66, 0.72))
    let dark = AIFinisher.natural(SIMD3(0.09, 0.05, 0.12), from: SIMD3(0.07, 0.07, 0.07))
    print("AI TEST natural: white", white, "sky", sky, "dark", dark)
    if white.min() < 0.985 { fail("white is grey") }
    if sky.y > 0.71 { fail("the sky is pale") }
    if dark.max() - dark.min() > 0.012 { fail("dark places are coloured") }
}

// Portrait
func texture(_ image: CIImage, _ part: CGRect) -> Float {
    let edges = image.cropped(to: part.insetBy(dx: -8, dy: -8)).applyingFilter("CIPhotoEffectMono").applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 4])
    return average(edges, part).y
}
func portrait(_ name: String, _ photo: Data, stop: Float, focus: SIMD2<Float>? = nil) throws -> (CIImage, CIImage) {
    let before = moved(CIImage(data: photo, options: [.applyOrientationProperty: true])!)
    let began = Date()
    let result = try finisher.finish(photo, fix: LensFix(), table: nil, effects: PhotoEffects(stop: stop, focus: focus))
    let after = CIImage(data: result.data, options: [.applyOrientationProperty: true])!
    print("AI TEST \(name):", PortraitBlur.note, String(format: "%.1f s", Date().timeIntervalSince(began)))
    sheet(before, after, name)
    return (before, after)
}
_ = try portrait("ai_7", jpeg(turned, [kCGImagePropertyOrientation as String: 6]), stop: 2)
if !PortraitBlur.note.contains("subject person") { fail("portrait did not find the person") }

/// A photo with a depth picture in it, stored sideways: the lower part of the upright photo is near.
do {
    let photo = moved(CIImage(contentsOf: URL(fileURLWithPath: "build/samples/2.jpg"))!.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 0.7]))
    let side = moved(photo.oriented(.left))        // orientation 6 turns it back
    let w = 240, h = 320                            // sideways like the photo
    var near = [Float](repeating: 0, count: w * h)
    // Upright top = left side of the stored picture (orientation 6).
    for y in 0..<h { for x in 0..<w { near[y * w + x] = 0.2 + 1.8 * Float(x) / Float(w - 1) } }
    let shape: [String: Any] = [kCGImagePropertyPixelFormat as String: Int(kCVPixelFormatType_DisparityFloat32), kCGImagePropertyWidth as String: w,
                                kCGImagePropertyHeight as String: h, kCGImagePropertyBytesPerRow as String: w * 4]
    let info: [String: Any] = [kCGImageAuxiliaryDataInfoData as String: near.withUnsafeBufferPointer { Data(buffer: $0) }, kCGImageAuxiliaryDataInfoDataDescription as String: shape]
    let data = NSMutableData()
    let d = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil)!
    let e = side.extent.integral.insetBy(dx: 1, dy: 1)
    CGImageDestinationAddImage(d, context.createCGImage(side, from: e, format: .RGBA8, colorSpace: p3)!, [kCGImagePropertyOrientation as String: 6] as CFDictionary)
    CGImageDestinationAddAuxiliaryDataInfo(d, kCGImageAuxiliaryDataTypeDisparity, info as CFDictionary)
    if !CGImageDestinationFinalize(d) { fail("no test photo with depth") }
    let source = CGImageSourceCreateWithData(data, nil)!
    if let map = PortraitBlur.depth(in: source, turn: .right) {
        print("AI TEST depth", map.width, map.height, "top", map.at(0.5, 0.05), "bottom", map.at(0.5, 0.95))
        if map.at(0.5, 0.05) > map.at(0.5, 0.95) { fail("the depth is upside down") }
        // Tap near the bottom of the upright photo: stored x is large.
        let (before, after) = try portrait("ai_8", data as Data, stop: 1.4, focus: SIMD2(0.93, 0.5))
        let plain = try finisher.finish(data as Data, fix: LensFix(), table: nil, effects: PhotoEffects())
        let sharp = CIImage(data: plain.data, options: [.applyOrientationProperty: true])!, a = after.extent
        let low = CGRect(x: a.width * 0.2, y: a.height * 0.04, width: a.width * 0.6, height: a.height * 0.06)
        let high = CGRect(x: a.width * 0.2, y: a.height * 0.85, width: a.width * 0.6, height: a.height * 0.1)
        print("AI TEST portrait edges: bottom", texture(after, low) / max(texture(sharp, low), 0.0001), "top", texture(after, high) / max(texture(sharp, high), 0.0001), before.extent.size)
        if texture(after, low) < texture(sharp, low) * 0.6 { fail("the sharp part is blurred") }
        if texture(after, high) > texture(sharp, high) * 0.75 { fail("the far part is not blurred") }
    } else { fail("the depth was not found") }
}
// Without AI, with a LUT, the thing in the middle
do {
    let photo = jpeg(CIImage(contentsOf: URL(fileURLWithPath: "build/samples/3.jpg"))!)
    let made = PhotoGrader.grade(photo, table: nil, strength: 1, effects: PhotoEffects(stop: 2))
    print("AI TEST portrait without AI:", PortraitBlur.note, made?.count ?? 0)
    if let made { sheet(moved(CIImage(data: photo)!), CIImage(data: made)!, "ai_9") } else { fail("portrait without AI") }
}

// Stops at once when the app goes to the background
do {
    _ = try finisher.finish(jpeg(person), fix: LensFix(), table: nil, effects: PhotoEffects(), isPaused: { true })
    fail("did not stop")
} catch AIError.paused { print("AI TEST pause ok") }

// A large source
var corners: [Float] = []
for k in 0..<8 { corners += [Float(k & 1), Float((k >> 1) & 1), Float(k >> 2)] }
let graded = try finisher.finish(jpeg(person), fix: LensFix(), table: LUTTable.float(size: 2, rgb: corners),
                                 effects: PhotoEffects(sharpen: 0.3, vignette: 0.5, blur: 0.5))
if graded.data.count < 10_000 { fail("LUT and effects") }

/// Memory in use now and the most so far, the way iOS counts it.
func memory() -> (Int, Int) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return (Int(info.phys_footprint / 1_000_000), Int(info.ledger_phys_footprint_peak / 1_000_000))
}
var clock = Date()
AIFinisher.step = {
    print("AI TEST memory after \($0):", String(format: "%.1f s,", Date().timeIntervalSince(clock)), "\(memory().0), most \(memory().1) MB")
    clock = Date()
}
for width in [3024.0, 6048.0] {     // finished by the arithmetic of makePicture
    let large = try autoreleasepool { () -> Data in
        jpeg(moved(person.transformed(by: CGAffineTransform(scaleX: width / person.extent.width, y: width / person.extent.width))))
    }
    context.clearCaches()
    print("AI TEST large \(width) starts with", memory())
    let began = Date()
    clock = began
    let result = try finisher.finish(large, fix: LensFix(), table: nil, effects: PhotoEffects())
    print("AI TEST large", result.summary, Date().timeIntervalSince(began), "s, memory", memory())
}
// The processor must make the same picture as the graphics chip: haze and spots
do {
    let photo = CIImage(contentsOf: URL(fileURLWithPath: "build/samples/1.jpg"))!
    var gains: [Float] = []
    for y in 0..<48 { for x in 0..<64 { let g: Float = hypot(Float(x) - 20, Float(y) - 12) < 6 ? 1.2 : 1; gains += [g, g, g] } }
    var fix = LensFix()
    fix.gain = processor.gainTexture(SpotMap(width: 64, height: 48, gains: gains, fieldOfView: 70, spots: [], date: Date()))
    fix.uniforms.spot = 1
    fix.uniforms.scale = SIMD2(0.8, 0.8)
    var pictures: [CIImage] = []
    for way in [false, true] {
        let fixer = try PhotoFixer(processor: processor, usesProcessor: way)
        var repair = PhotoRepair(fixer: fixer, fix: fix, dehaze: 0.6)
        repair.isStrong = true
        let began = Date()
        pictures.append(CIImage(cgImage: fixer.run(photo, repair: repair, isLight: false)!))
        print("AI TEST fix on", way ? "processor" : "graphics", String(format: "%.2f s", Date().timeIntervalSince(began)), "haze", fixer.lastHaze)
    }
    var worst: Float = 0
    for y in 0..<12 { for x in 0..<16 {
        let part = CGRect(x: 20 + x * 120, y: 20 + y * 120, width: 24, height: 24)
        let d = average(pictures[0], part) - average(pictures[1], part)
        worst = max(worst, abs(d.x), abs(d.y), abs(d.z))
    } }
    print("AI TEST largest difference", worst)
    if worst > 0.012 { fail("processor and graphics chip disagree") }
}
// A street at night: the dark must stay dark and calm, and a lamp is no sun.
do {
    let photo = CIImage(contentsOf: URL(fileURLWithPath: "build/samples/4.jpg"))!
    var night = photo.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.34, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.3, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0.26, w: 0)])
    for (x, y, r) in [(450.0, 1100.0, 330.0), (1500.0, 900.0, 260.0), (1000.0, 1250.0, 240.0)] {
        let lamp = CIFilter(name: "CIRadialGradient", parameters: ["inputCenter": CIVector(x: x, y: y), "inputRadius0": r * 0.5, "inputRadius1": r, "inputColor0": CIColor(red: 1, green: 0.95, blue: 0.85), "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)])!.outputImage!
        night = lamp.composited(over: night)
    }
    night = night.cropped(to: photo.extent)
    let exif: [String: Any] = [kCGImagePropertyExifISOSpeedRatings as String: [1000], kCGImagePropertyExifExposureTime as String: 0.72]
    for (name, properties) in [("ai_day", [String: Any]()), ("ai_night", [kCGImagePropertyExifDictionary as String: exif])] {
        guard let (after, result) = try run(name, jpeg(night, properties)) else { fail("night"); continue }
        let corner = CGRect(x: 1500, y: 40, width: 300, height: 200), large = CGRect(x: 3000, y: 80, width: 600, height: 400)
        let was = average(night, corner), now = average(after, large)
        print("AI TEST \(name) dark corner", was, now, "texture", texture(night, corner), texture(after, large))
        guard name == "ai_night" else { continue }
        if !result.summary.contains("night") { fail("night was not seen") }
        if now.sum() > was.sum() * 1.15 + 0.01 { fail("the dark got brighter") }
        if now.sum() < was.sum() * 0.6 { fail("the dark got black") }
    }
}
// Plants get the green look by themselves, other photos do not.
do {
    struct Pack: Decodable { struct Item: Decodable { let id: String; let offset: Int }; let size: Int; let looks: [Item] }
    let pack = try JSONDecoder().decode(Pack.self, from: Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.json")))
    let green = LUTTable.packed(size: pack.size, data: try Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.bin")),
                                offset: pack.looks.first { $0.id == "akaar.lush-green" }!.offset)
    for (i, n) in [6, 7, 4].enumerated() {
        guard let file = try? Data(contentsOf: URL(fileURLWithPath: "build/samples/\(n).jpg")), let (_, result) = try run("ai_green\(i + 1)", file, plantLook: green) else { print("AI TEST no sample \(n)"); continue }
        // 6 is a tree in front of the sky, 7 a flower close up.
        let isPlant = n == 7
        print("AI TEST green", n, result.summary)
        if isPlant != result.summary.contains("lush green") { fail("the green look is on the wrong photo") }
    }
}
// A mirrored selfie: every quarter of the result has to belong to the same quarter of the photo.
do {
    let data = jpeg(CIImage(contentsOf: URL(fileURLWithPath: "build/samples/4.jpg"))!, [kCGImagePropertyOrientation as String: 5])
    if let (after, _) = try run("ai_mirror", data) {
        let before = CIImage(data: data, options: [.applyOrientationProperty: true])!, e = before.extent, f = after.extent
        func quarters(_ i: CIImage, _ r: CGRect) -> [Float] {
            [(0.0, 0.0), (0.5, 0.0), (0.0, 0.5), (0.5, 0.5)].map { average(i, CGRect(x: r.minX + r.width * $0.0, y: r.minY + r.height * $0.1, width: r.width / 2, height: r.height / 2)).sum() / 3 }
        }
        let a = quarters(before, e), b = quarters(after, f)
        print("AI TEST mirrored", e.size, f.size, a, b)
        if abs(e.width / e.height - f.width / f.height) > 0.02 || a.indices.sorted(by: { a[$0] < a[$1] }) != b.indices.sorted(by: { b[$0] < b[$1] }) { fail("the mirrored photo is turned") }
    } else { fail("mirrored") }
}
print("AI TEST done")
