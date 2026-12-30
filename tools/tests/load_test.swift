// Runs 4K frames through noise reduction, background blur and recording, like the app does, and times the GPU.
import CoreImage
import CoreVideo
import Foundation
import Metal

let processor = try FrameProcessor()
let reducer = try NoiseReducer(processor: processor)
let backdrops = try BackdropMaker(processor: processor)
let veils = try VeilMaker(processor: processor)
let guides = try GuideMaker(processor: processor)
let context = CIContext()
let map = SpotMap(width: 256, height: 192, gains: [Float](repeating: 1.05, count: 256 * 192 * 3), fieldOfView: 70, spots: [], date: Date())
let gain = processor.gainTexture(map)
let photo = CIImage(contentsOf: URL(fileURLWithPath: "tools/tests/person.jpg"))!.oriented(.left)
let place = photo.transformed(by: CGAffineTransform(translationX: -photo.extent.minX, y: -photo.extent.minY))
    .transformed(by: CGAffineTransform(scaleX: 3840 / photo.extent.width, y: 3840 / photo.extent.width))

func buffer() -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
    return made!
}
/// Same picture every time, new noise every time.
func camera(_ seed: UInt64) -> CVPixelBuffer {
    let b = buffer()
    context.render(place, to: b, bounds: CGRect(x: 0, y: 300, width: 3840, height: 2160), colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
    CVPixelBufferLockBaseAddress(b, [])
    let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var state = seed &* 6364136223846793005 &+ 1
    for y in 0..<2160 {
        let line = (base + y * row).assumingMemoryBound(to: UInt16.self)
        for x in 0..<3840 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let noise = Int(truncatingIfNeeded: state >> 58) - 32                      // about +-32 codes of 1023
            line[x] = UInt16(min(max(Int(line[x] >> 6) + noise / 2, 64), 940) << 6)
        }
    }
    CVPixelBufferUnlockBaseAddress(b, [])
    return b
}
func luma(_ b: CVPixelBuffer) -> [Float] {
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var values: [Float] = []
    for i in 0..<400 {
        let line = (base + (900 + i / 20) * row).assumingMemoryBound(to: UInt16.self)
        values.append(Float(line[3300 + i % 20] >> 6))
    }
    return values
}
func spread(_ v: [Float]) -> Float {
    let m: Float = v.reduce(0, +) / Float(v.count)
    var sum: Float = 0
    for x in v { sum += (x - m) * (x - m) }
    return (sum / Float(v.count)).squareRoot()
}

let frames = (0..<6).map { camera(UInt64($0 + 3)) }
var bad = false
for (name, calm, blur) in [("plain", false, false), ("noise reduction", true, false), ("noise reduction + fix", true, false), ("noise reduction + enhance + fix", true, false), ("noise reduction + blur + enhance + fix", true, true)] {
    reducer.reset(); backdrops.reset()
    let done = DispatchGroup()
    var look = LookState()
    look.blur = blur ? 0.6 : 0
    var last: CVPixelBuffer?, before: CVPixelBuffer?, found = 0, peak = 0
    let began = Date()
    for i in 0..<48 {
        let input = frames[i % 6]
        let clean = calm ? reducer.clean(input) : nil
        var fix = LensFix()
        if name.hasSuffix("fix") {
            fix.gain = gain
            fix.uniforms = FixUniforms(scale: SIMD2(1, 0.75), spot: 1, haze: hazePart(0.25))
            fix.veil = veils.veil(for: .video(input, clean), every: 2)
        }
        if name.contains("enhance") {
            fix.enhance(flat: true, iso: 400, isClean: true)
            fix.guide = guides.guide(for: .video(input, clean), fix: fix, every: 1)
        }
        let backdrop = blur ? backdrops.make(from: input, clean: clean, eightBit: false, amount: 0.6, angle: 90, fix: fix) : nil
        if backdrop != nil { found += 1 }
        let output = buffer()
        done.enter()
        processor.record(input: .video(input, clean), backdrop: backdrop, fix: fix, output: output, look: look) { ok in
            if !ok { bad = true }
            done.leave()
        }
        peak = max(peak, processor.unfinished)
        before = last
        last = output
        if blur, i == 3 { Thread.sleep(forTimeInterval: 2) }       // the first search loads the model
        if i % 3 == 2 { done.wait() }
    }
    done.wait()
    let each: Double = (Date().timeIntervalSince(began) - (blur ? 2 : 0)) / 48 * 1000
    let v = luma(last!)
    // Same picture, new noise: whatever differs between two frames is noise.
    let change = zip(v, luma(before!)).map { $0 - $1 }
    print(name, String(format: "| %.1f ms per frame | level %.0f | noise %.2f", each, v.reduce(0, +) / 400, spread(change) / 1.414),
          "| frames with blur", found, "| most jobs waiting", peak, "| left", processor.unfinished, "|", reducer.summary)
    if blur, let image = CIContext().jpegRepresentation(
        of: CIImage(cvPixelBuffer: last!).transformed(by: CGAffineTransform(scaleX: 0.2, y: 0.2)),
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:]) {
        try image.write(to: URL(fileURLWithPath: "build/test/person_load.jpg"))
        if found == 0 { bad = true }
    }
}
print(bad ? "LOAD TEST FAILED" : "LOAD TEST OK")
