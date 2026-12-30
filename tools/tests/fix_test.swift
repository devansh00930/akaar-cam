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
// Strong P3 red stays a strong red, and a bright red lamp keeps its rings
do {
    let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    let w = 1024, h = 768
    var pixels = [UInt8](repeating: 255, count: w * h * 4)
    for y in 0..<h { for x in 0..<w {
        let d = Float((x - 512) * (x - 512) + (y - 384) * (y - 384)).squareRoot()
        let lamp = d < 200
        pixels[(y * w + x) * 4] = lamp ? UInt8(238 + 10 * sin(d / 8)) : 40
        pixels[(y * w + x) * 4 + 1] = lamp ? 20 : 34
        pixels[(y * w + x) * 4 + 2] = lamp ? 34 : 32
    } }
    let lamp = CIImage(bitmapData: Data(pixels), bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: p3)
    let data = try CIContext().heif10Representation(of: lamp, colorSpace: p3, options: [:])
    let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, dehaze: 0.25, enhance: true))!
    let after = CIImage(data: done)!
    let bright = value(after, 0.5 + 113.0 / 1024, 0.5, 3, space: p3), dark = value(after, 0.5 + 138.0 / 1024, 0.5, 3, space: p3)
    print("P3 red before 0.97/0.89, green 0.08 | after", bright, dark)
    check(bright[1] < 0.13 && bright[0] - dark[0] > 0.02 && bright[0] < 1.002, "strong red keeps its colour and rings")
}
// HDR layer: turned with the picture, bright part stays bright
do {
    let grey = CIImage(color: CIColor(red: 0.6, green: 0.6, blue: 0.6, colorSpace: srgb)!).cropped(to: CGRect(x: 0, y: 0, width: 1024, height: 768))
    let data = photo(grey, turn: 6, glow: true)
    let wide = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    guard let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, dehaze: 0.01)),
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
    guard let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, dehaze: 0.25, enhance: true)),
          let after = CIImage(data: done) else { check(false, "enhance \(file.lastPathComponent)"); continue }
    print("enhanced", file.lastPathComponent, before.extent.width, before.extent.height, String(format: "in %.1f s", Date().timeIntervalSince(began)))
    let size = max(before.extent.width, before.extent.height), k = 700 / size
    let left = before.transformed(by: CGAffineTransform(scaleX: k, y: k)), right = after.transformed(by: CGAffineTransform(scaleX: k, y: k))
        .transformed(by: CGAffineTransform(translationX: before.extent.width * k + 6, y: 0))
    try? CIContext().jpegRepresentation(of: right.composited(over: left).cropped(to: left.extent.union(right.extent)), colorSpace: srgb,
                                        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8])?
        .write(to: URL(fileURLWithPath: "build/test/person_fix_\(index).jpg"))
}
// ---------- 5. Enhance on video: Simple (with the Natural LUT) and flat log ----------
let guides = try GuideMaker(processor: processor)
let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.json"))) as! [String: Any]
let bin = try Data(contentsOf: URL(fileURLWithPath: "App/Resources/looks.bin"))
let natural = LUTTable.packed(size: 33, data: bin, offset: ((json["looks"] as! [[String: Any]]).first { $0["id"] as? String == "clean.natural" }!)["offset"] as! Int)
func cube(_ edits: Edits) -> MTLTexture {
    guard case .float(let n, let rgb) = edits.combined(with: natural, strength: 1) else { fatalError() }
    let d = MTLTextureDescriptor()
    d.textureType = .type3D; d.pixelFormat = .rgba16Float; d.width = n; d.height = n; d.depth = n; d.usage = .shaderRead
    let t = processor.device.makeTexture(descriptor: d)!
    var v: [Float16] = []
    for i in stride(from: 0, to: rgb.count, by: 3) { v += [Float16(rgb[i]), Float16(rgb[i + 1]), Float16(rgb[i + 2]), 1] }
    t.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0, withBytes: v, bytesPerRow: n * 8, bytesPerImage: n * n * 8)
    return t
}
var more = Edits(); more[.vibrance] = 0.3; more[.contrast] = 0.06; more[.exposure] = -0.14; more[.highlights] = -0.35
let plainCube = cube(Edits()), richCube = cube(more)
func video(_ image: CIImage) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
    let k = max(3840 / image.extent.width, 2160 / image.extent.height)
    let big = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
    let e = big.extent
    // Half the light, so white stays below the HDR part of the camera picture
    CIContext().render(big.applyingFilter("CIExposureAdjust", parameters: ["inputEV": -0.6])
        .transformed(by: CGAffineTransform(translationX: -e.midX + 1920, y: -e.midY + 1080)), to: made!,
        bounds: CGRect(x: 0, y: 0, width: 3840, height: 2160), colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_HLG))
    return made!
}
func recorded(_ input: CVPixelBuffer, enhance: Bool, flat: Bool, iso: Float = 100) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
    for (key, v) in [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2), (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                     (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] { CVBufferSetAttachment(made!, key, v, .shouldPropagate) }
    var fix = LensFix(), look = LookState()
    if enhance {
        fix.enhance(flat: flat, iso: iso, isClean: true)
        guides.reset()
        fix.guide = guides.guide(for: .video(input, nil), fix: fix, every: 1)
    }
    if !flat { look.lut = enhance ? richCube : plainCube }
    let done = DispatchSemaphore(value: 0)
    processor.record(input: .video(input, nil), backdrop: nil, fix: fix, output: made!, look: look) { _ in done.signal() }
    done.wait()
    return made!
}
func level(_ b: CVPixelBuffer, _ x0: Int, _ y0: Int, _ side: Int) -> (mean: Float, fine: Float) {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var sum: Float = 0, change: Float = 0
    for y in y0..<y0 + side { let line = (base + y * row).assumingMemoryBound(to: UInt16.self)
        for x in x0..<x0 + side { sum += Float(line[x] >> 6); change += abs(Float(line[x] >> 6) - Float(line[x + 3] >> 6)) } }
    return (sum / Float(side * side), change / Float(side * side))
}
for (index, file) in files.enumerated() {
    guard let image = CIImage(contentsOf: file, options: [.applyOrientationProperty: true]) else { continue }
    let input = video(image)
    var pictures: [CIImage] = []
    for flat in [false, true] {
        let a = recorded(input, enhance: false, flat: flat), b = recorded(input, enhance: true, flat: flat)
        let before = level(a, 1200, 500, 1000), after = level(b, 1200, 500, 1000)
        print("video", file.lastPathComponent, flat ? "log" : "simple", String(format: "| level %.0f -> %.0f | detail %.2f -> %.2f", before.mean, after.mean, before.fine, after.fine))
        if flat { check(abs(before.mean - after.mean) < 6, "log keeps its light") }
        check(after.fine > before.fine, "video has more detail")
        for (k, x) in [a, b].enumerated() {
            pictures.append(CIImage(cvPixelBuffer: x).transformed(by: CGAffineTransform(scaleX: 0.18, y: 0.18))
                .transformed(by: CGAffineTransform(translationX: CGFloat(k) * 696, y: flat ? 0 : 394)))
        }
    }
    let sheet = pictures.dropFirst().reduce(pictures[0]) { $1.composited(over: $0) }
    try? CIContext().jpegRepresentation(of: sheet.cropped(to: CGRect(x: 0, y: 0, width: 1388, height: 783)), colorSpace: srgb,
                                        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8])?
        .write(to: URL(fileURLWithPath: "build/test/person_video_\(index).jpg"))
}
// Grain of a plain wall must not be sharpened
do {
    let grain = wall(5, shift: 0, width: 3840, height: 2160), a = level(recorded(grain, enhance: false, flat: true, iso: 1600), 1500, 900, 300)
    let b = level(recorded(grain, enhance: true, flat: true, iso: 1600), 1500, 900, 300)
    print(String(format: "grain %.2f -> %.2f, level %.1f -> %.1f", a.fine, b.fine, a.mean, b.mean))
    check(b.fine < a.fine * 1.15 && abs(a.mean - b.mean) < 1.5, "grain stays the same")
}

// Photo texture and grain at half size, 1:1, before | after
for (index, file) in files.enumerated() where index == 1 || index == 2 || index == 3 {
    guard let data = try? Data(contentsOf: file), let before = CIImage(data: data),
          let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, dehaze: 0.25, enhance: true)), let after = CIImage(data: done) else { continue }
    let box = CGRect(x: before.extent.midX - 340, y: before.extent.midY - 200, width: 680, height: 460)
    let left = before.cropped(to: box).transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
    let right = after.cropped(to: box).transformed(by: CGAffineTransform(translationX: -box.minX + 686, y: -box.minY))
    try? CIContext().jpegRepresentation(of: right.composited(over: left), colorSpace: srgb, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.9])?
        .write(to: URL(fileURLWithPath: "build/test/person_crop_\(index).jpg"))
}

// Dehaze: a clear picture is left alone, a hazy one gets its black back
do {
    let clear = hazePart(slider: 0.25, dark: 0.012, mean: 0.5), hazy = hazePart(slider: 0.25, dark: 0.1, mean: 1.2)
    print("haze part clear", clear, "hazy", hazy, "slider 0:", hazePart(slider: 0, dark: 0.1, mean: 1))
    check(clear == 0 && hazy > 0.08 && hazy < 0.12, "haze is measured")
    let clean = CIImage(contentsOf: files[1])!
    let meterA = HazeMeter(), meterB = HazeMeter()
    let a = meterA.part(.video(video(clean), nil), slider: 0.25)
    let grey = CIImage(color: CIColor(red: 0.42, green: 0.42, blue: 0.42)).cropped(to: clean.extent)
    let fog = grey.applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: clean])
    let mixed = clean.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": fog, "inputTime": 0.5])
    let b = meterB.part(.video(video(mixed), nil), slider: 0.25)
    print("video haze clear", a, "fog", b)
    check(b > a + 0.03, "video haze is measured")
}

// 48 MP must work too
do {
    let big = CIImage(contentsOf: files[0])!
    let k = 8064 / big.extent.width
    let data = photo(big.transformed(by: CGAffineTransform(scaleX: k, y: k)).cropped(to: CGRect(x: 0, y: 0, width: 8064, height: 6048)), turn: 6)
    let began = Date()
    let done = PhotoGrader.grade(data, table: nil, strength: 1, repair: PhotoRepair(fixer: fixer, dehaze: 0.25, enhance: true)).flatMap { CIImage(data: $0) }
    print("48 MP", done?.extent.size ?? .zero, String(format: "in %.1f s", Date().timeIntervalSince(began)))
    check(done?.extent.height == 8064, "48 MP photo finished")
}
print(bad ? "FIX TEST FAILED" : "FIX TEST OK")
