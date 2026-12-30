// Spot Fix, Dehaze and Enhance on photos and frames, with spots and haze that are drawn in first.
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

let processor = try FrameProcessor()
let fixer = try PhotoFixer(processor: processor)
let context = CIContext(options: [.workingColorSpace: NSNull()])
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
var bad = false
func check(_ ok: Bool, _ text: String) { print(ok ? "ok " : "error:", text); if !ok { bad = true } }

/// Spots of the real phone, a little stronger, plus a faint one.
let spots: [(x: Float, y: Float, r: Float, d: Float)] = [(0.136, 0.162, 0.015, 0.09), (0.739, 0.159, 0.015, 0.07), (0.5, 0.6, 0.02, 0.03)]
func shade(_ x: Float, _ y: Float) -> Float {           // y on the 4:3 picture, 0...1
    var v: Float = 1
    for s in spots {
        let dx = x - s.x, dy = (y - s.y) * 0.75
        v *= 1 - s.d * exp(-(dx * dx + dy * dy) / (2 * s.r * s.r * 0.45))
    }
    return v
}
func hlg(_ e: Float) -> Float { e <= 1 / 12 ? (3 * e).squareRoot() : 0.17883277 * log(12 * e - 0.28466892) + 0.55991073 }

// ---------- 1. Calibration from camera frames of a wall ----------
func wall(_ seed: UInt64, shift: Float, width: Int, height: Int, crop: Float = 1) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
    let b = made!
    CVPixelBufferLockBaseAddress(b, [])
    let y0 = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, r0 = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    let c0 = CVPixelBufferGetBaseAddressOfPlane(b, 1)!, r1 = CVPixelBufferGetBytesPerRowOfPlane(b, 1)
    var state = seed &* 6364136223846793005 &+ 1
    let tall = Float(height) / Float(width) / 0.75
    for y in 0..<height {
        let line = (y0 + y * r0).assumingMemoryBound(to: UInt16.self)
        for x in 0..<width {
            let u = 0.5 + ((Float(x) + 0.5) / Float(width) - 0.5) * crop, v = 0.5 + ((Float(y) + 0.5) / Float(height) - 0.5) * tall * crop
            let far = (u - 0.5) * (u - 0.5) + (v - 0.5) * (v - 0.5) * 0.56
            var light: Float = 0.10 * (1 - 0.5 * far) * (1 + 0.1 * u) * shade(u, v)
            light *= 1 + 0.01 * sin((u + shift) * 90) * sin((v - shift) * 70)          // wall texture, moves with the phone
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Int(truncatingIfNeeded: state >> 59) - 16) * 0.5
            line[x] = UInt16(min(max(64 + 876 * hlg(light) + noise, 64), 940).rounded()) << 6
        }
    }
    for y in 0..<height / 2 {
        let line = (c0 + y * r1).assumingMemoryBound(to: UInt16.self)
        for x in 0..<width { line[x] = 512 << 6 }
    }
    CVPixelBufferUnlockBaseAddress(b, [])
    return b
}
let frames = (0..<9).map { wall(UInt64($0 + 1), shift: Float($0) * 0.013, width: 1920, height: 1440) }
let meter = try WallMeter(processor: processor)
let ready = DispatchSemaphore(value: 0)
var sums: WallMeter.Sums?
meter.begin { sums = $0; ready.signal() }
for i in 0..<WallMeter.frames { meter.add(.video(frames[i / 10], nil)); if i % 6 == 5 { Thread.sleep(forTimeInterval: 0.02) } }
_ = ready.wait(timeout: .now() + 30)
guard let sums else { print("error: no sums"); exit(1) }
let map = try SpotFinder.analyse(first: sums.first, second: sums.second, clipped: sums.clipped, fieldOfView: 70,
                                 hints: [SIMD2(0.136, 0.162), SIMD2(0.739, 0.159)])
for s in map.spots { print(String(format: "found %.3f %.3f size %.3f depth %.1f%% left %.2f%%", s.x, s.y, s.size, s.depth * 100, s.left * 100)) }
check(map.spots.count == 3, "three spots found from 90 frames")
check(map.spots.contains { abs($0.x - 0.136) < 0.01 && abs($0.y - 0.162) < 0.012 }, "spot A at its place")

// ---------- 2. The map on video frames: 16:9, and 2x crop ----------
func lumaRow(_ b: CVPixelBuffer, _ u: Float, _ v: Float) -> Float {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var sum: Float = 0
    for y in -9...9 { for x in -9...9 {
        sum += Float((base + (Int(v * Float(h)) + y) * row).assumingMemoryBound(to: UInt16.self)[Int(u * Float(w)) + x] >> 6)
    } }
    return sum / 361
}
let faint = spots[2]
for (name, zoom, spot) in [("16:9", Float(1), spots[1]), ("16:9 faint", 1, faint), ("2x", 2, faint)] {
    let input = wall(77, shift: 0.3, width: 3840, height: 2160, crop: 1 / zoom)
    let scale = LensFix.scale(fieldOfView: 70, mapFieldOfView: 70, zoom: zoom, aspect: 9.0 / 16)
    // Place of the spot in this frame
    let u = 0.5 + (spot.x - 0.5) / scale.x, v = 0.5 + (spot.y - 0.5) / scale.y
    guard v > 0.03, v < 0.97 else { print("spot is outside of", name); continue }
    var levels: [Float] = []
    for on in [false, true] {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        var fix = LensFix()
        if on { fix.gain = processor.gainTexture(map); fix.uniforms.spot = 1; fix.uniforms.scale = scale }
        let done = DispatchSemaphore(value: 0)
        processor.record(input: .video(input, nil), backdrop: nil, fix: fix, output: made!, look: LookState()) { _ in done.signal() }
        done.wait()
        let near = (lumaRow(made!, u + 0.07 * zoom, v) + lumaRow(made!, u - 0.07 * zoom, v)) / 2
        levels.append(near - lumaRow(made!, u, v))
    }
    // One stop is 0.0855 * 876 = 75 codes in log.
    print(name, String(format: "| darker than around it: before %.1f codes, after %.1f codes", levels[0], levels[1]))
    check(abs(levels[1]) < max(0.35 * abs(levels[0]), 0.9), "\(name) spot is gone in log video")
}

// ---------- 3. Photos ----------
func photo(_ image: CIImage, turn: Int, glow: Bool = false) -> Data {
    let data = NSMutableData()
    let d = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil)!
    let picture = CIContext().createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: srgb)!
    CGImageDestinationAddImage(d, picture, [kCGImagePropertyOrientation: turn, kCGImageDestinationLossyCompressionQuality: 0.98,
                                            kCGImagePropertyMakerAppleDictionary: glow ? ["33": 1.0, "48": 0.0] : [:]] as [CFString: Any] as CFDictionary)
    if glow {
        let w = 512, h = 384
        var bytes = Data(count: w * h)
        for y in 0..<h { for x in 0..<w where x < 128 && y < 96 { bytes[y * w + x] = 255 } }      // top left corner glows
        let meta = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(meta, "http://ns.apple.com/HDRGainMap/1.0/" as CFString, "HDRGainMap" as CFString, nil)
        CGImageMetadataSetValueWithPath(meta, nil, "HDRGainMap:HDRGainMapVersion" as CFString, "65536" as CFString)
        CGImageDestinationAddAuxiliaryDataInfo(d, kCGImageAuxiliaryDataTypeHDRGainMap, [
            kCGImageAuxiliaryDataInfoData: bytes,
            kCGImageAuxiliaryDataInfoDataDescription: [kCGImagePropertyPixelFormat: Int(kCVPixelFormatType_OneComponent8), kCGImagePropertyWidth: w,
                                                       kCGImagePropertyHeight: h, kCGImagePropertyBytesPerRow: w] as [CFString: Any],
            kCGImageAuxiliaryDataInfoMetadata: meta
        ] as [CFString: Any] as CFDictionary)
    }
    if !CGImageDestinationFinalize(d) { print("error: test photo") }
    return data as Data
}
func value(_ image: CIImage, _ u: CGFloat, _ v: CGFloat, _ side: CGFloat = 12, space: CGColorSpace = srgb) -> [Float] {
    var p = [Float](repeating: 0, count: 4)
    let e = image.extent, part = CGRect(x: e.minX + u * e.width - side / 2, y: e.maxY - v * e.height - side / 2, width: side, height: side)
    CIContext().render(image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: part)]), toBitmap: &p, rowBytes: 16,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: space)
    return p
}
do {
    let w = 2016, h = 1512
    var pixels = [UInt8](repeating: 255, count: w * h * 4)
    for y in 0..<h { for x in 0..<w {
        let s = shade((Float(x) + 0.5) / Float(w), (Float(y) + 0.5) / Float(h))
        for (c, l) in [Float(0.30), 0.42, 0.62].enumerated() { pixels[(y * w + x) * 4 + c] = UInt8(PhotoPlan.normal(l * s) * 255 + 0.5) }
    } }
    let sky = CIImage(bitmapData: Data(pixels), bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: srgb)
    var fix = LensFix(gain: processor.gainTexture(map))
    fix.uniforms.spot = 1
    for turn in [1, 6, 3] {
        let data = photo(sky, turn: turn)
        guard let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, fix: fix)),
              let before = CIImage(data: data, options: [.applyOrientationProperty: true]), let after = CIImage(data: done) else { check(false, "photo"); continue }
        // sensor -> upright
        let (x, y) = (CGFloat(spots[0].x), CGFloat(spots[0].y))
        let (u, v) = turn == 6 ? (1 - y, x) : turn == 3 ? (1 - x, 1 - y) : (x, y)
        func dark(_ i: CIImage) -> Float { (value(i, u + 0.09, v)[1] + value(i, u, v + 0.09)[1]) / 2 - value(i, u, v)[1] }
        print("photo turned", turn, "size", after.extent.width, after.extent.height, String(format: "| before %.4f after %.4f", dark(before), dark(after)))
        check(abs(dark(after)) < 0.25 * dark(before) && after.extent.size == before.extent.size, "sky spot fixed in a photo turned \(turn)")
    }
}
// HDR layer: turned with the picture, bright part stays bright
do {
    let grey = CIImage(color: CIColor(red: 0.6, green: 0.6, blue: 0.6, colorSpace: srgb)!).cropped(to: CGRect(x: 0, y: 0, width: 1024, height: 768))
    let data = photo(grey, turn: 6, glow: true)
    let wide = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    guard let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, haze: 0.001)),
          CGImageSourceCreateWithData(data as CFData, nil).flatMap({ CGImageSourceCopyPropertiesAtIndex($0, 0, nil) }).map({ print("notes", ($0 as NSDictionary)["{MakerApple}"] ?? "none") }) != nil,
          let a = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]), let b = CIImage(data: done, options: [.expandToHDR: true]) else { print("error: hdr"); exit(1) }
    let source = CGImageSourceCreateWithData(done as CFData, nil)!
    print("HDR layer kept:", CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil)
    // Top left of the sensor is top right of the upright photo.
    print("HDR before", value(a, 0.9, 0.1, space: wide)[1], value(a, 0.1, 0.9, space: wide)[1], "after", value(b, 0.9, 0.1, space: wide)[1], value(b, 0.1, 0.9, space: wide)[1])
    check(abs(value(a, 0.9, 0.1, space: wide)[1] - value(b, 0.9, 0.1, space: wide)[1]) < 0.08, "HDR glow is the same after the fix")
    let plain = CIImage(data: done)!
    check(value(plain, 0.5, 0.5)[1] > 0.5, "HDR photo is not black")
}

// ---------- 4. Enhance on real photos: before | after ----------
var files = [URL(fileURLWithPath: "tools/tests/person.jpg")]
files += (1...5).map { URL(fileURLWithPath: "build/samples/\($0).jpg") }
for (index, file) in files.enumerated() {
    guard let data = try? Data(contentsOf: file), let before = CIImage(data: data, options: [.applyOrientationProperty: true]) else { continue }
    let began = Date()
    guard let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, haze: hazePart(0.25), enhance: true)),
          let after = CIImage(data: done) else { check(false, "enhance \(file.lastPathComponent)"); continue }
    print("enhanced", file.lastPathComponent, before.extent.width, before.extent.height, String(format: "in %.1f s", Date().timeIntervalSince(began)))
    let size = max(before.extent.width, before.extent.height), k = 700 / size
    let left = before.transformed(by: CGAffineTransform(scaleX: k, y: k)), right = after.transformed(by: CGAffineTransform(scaleX: k, y: k))
        .transformed(by: CGAffineTransform(translationX: before.extent.width * k + 6, y: 0))
    try? CIContext().jpegRepresentation(of: right.composited(over: left).cropped(to: left.extent.union(right.extent)), colorSpace: srgb,
                                        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8])?
        .write(to: URL(fileURLWithPath: "build/test/person_fix_\(index).jpg"))
}
// 48 MP must work too
do {
    let big = CIImage(contentsOf: files[0])!
    let k = 8064 / big.extent.width
    let data = photo(big.transformed(by: CGAffineTransform(scaleX: k, y: k)).cropped(to: CGRect(x: 0, y: 0, width: 8064, height: 6048)), turn: 6)
    let began = Date()
    let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, haze: 0.04, enhance: true)).flatMap { CIImage(data: $0) }
    print("48 MP", done?.extent.size ?? .zero, String(format: "in %.1f s", Date().timeIntervalSince(began)))
    check(done?.extent.height == 8064, "48 MP photo finished")
}
print(bad ? "FIX TEST FAILED" : "FIX TEST OK")
