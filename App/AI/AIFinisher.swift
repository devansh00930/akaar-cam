import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import ImageIO

enum AIError: LocalizedError {
    case missingModel
    case paused
    case failed

    var errorDescription: String? {
        switch self {
        case .missingModel: return "The AI model is missing from the app."
        case .paused: return "Waiting for the app to open again."
        case .failed: return "The AI could not finish this photo."
        }
    }
}

/// The photo AI: understands the photo, takes off haze and noise, adds detail and sets light and colour.
/// Call on one serial queue. It never uses the graphics chip, because iOS takes that away when the app is closed.
/// `fixer` must be made with usesProcessor.
final class AIFinisher {
    struct Result {
        let data: Data
        let summary: String
        let insight: PhotoInsight
    }

    private let fixer: PhotoFixer
    private let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.displayP3)!
    private var models: [String: MLModel] = [:]
    private var units = AIFinisher.units
    /// Three colour tables, red fastest. The tone model says how to mix them.
    private lazy var tables: [Float] = {
        guard let url = Bundle.main.url(forResource: "tone", withExtension: "bin"), let data = try? Data(contentsOf: url) else { return [] }
        return data.withUnsafeBytes { $0.bindMemory(to: Float16.self).map(Float.init) }
    }()
    /// The graphics chip is busy with the camera preview, the Neural Engine is free.
    static var units = MLComputeUnits.cpuAndNeuralEngine
    /// Tells the test how much memory each step takes.
    static var step: ((String) -> Void)?
    static let tile = 512
    static let margin = 16      // a multiple of 16, so the tiles fit together without seams

    init(fixer: PhotoFixer) { self.fixer = fixer }

    /// When the Neural Engine refuses, for example in a closed app, the processor does the same more slowly.
    private func predict(_ name: String, _ features: MLFeatureProvider) throws -> MLFeatureProvider {
        do { return try model(name).prediction(from: features) } catch {
            guard units != .cpuOnly else { throw error }
            Diagnostics.shared.note("Neural Engine refused: \(error.localizedDescription)")
            units = .cpuOnly
            models = [:]
            return try model(name).prediction(from: features)
        }
    }

    var engineName: String { units == .cpuOnly ? "processor" : "Neural Engine" }

    /// Try the Neural Engine again for the next photo.
    private func resetUnits() {
        guard units != AIFinisher.units else { return }
        units = AIFinisher.units
        models = [:]
    }

    private func model(_ name: String) throws -> MLModel {
        if let model = models[name] { return model }
        guard let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") else { throw AIError.missingModel }
        let setup = MLModelConfiguration()
        setup.computeUnits = units
        let model = try MLModel(contentsOf: url, configuration: setup)
        models[name] = model
        return model
    }

    /// `isPaused` is asked all the time: iOS gives no graphics to an app in the background.
    func finish(_ photo: Data, fix: LensFix, table: LUTTable?, effects: PhotoEffects,
                isPaused: () -> Bool = { false }, progress: (Double) -> Void = { _ in }) throws -> Result {
        resetUnits()
        return try autoreleasepool {
            guard let plain = CIImage(data: photo) else { throw AIError.failed }
            let turn = CGImagePropertyOrientation(rawValue: (plain.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1) ?? .up

            // 1. What is it?
            let insight = PhotoBrain.look(at: plain.oriented(turn), context: context)
            if isPaused() { throw AIError.paused }

            AIFinisher.step?("look")
            // 2. Lens spots and haze, on the picture as the sensor saw it.
            var repair = PhotoRepair(fixer: fixer, fix: fix, dehaze: max(fix.dehaze, 0.25))
            // A dark portrait has soft shadows of its own, so there the measuring is more careful.
            repair.isStrong = insight.subject != .person
            let isLarge = plain.extent.width * plain.extent.height > 16_000_000
            guard let kept = autoreleasepool(invoking: { () -> Stored? in
                fixer.run(plain, repair: repair, isLight: false).flatMap { stored(CIImage(cgImage: $0).oriented(turn), isExact: !isLarge) }
            }) else { throw AIError.failed }
            let photoNow = kept.image
            context.clearCaches()
            if isPaused() { throw AIError.paused }

            AIFinisher.step?("fix")
            let noise = fixer.noiseLevel(of: plain)
            let exif = plain.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 0
            let isNoisy = noise > 0.045 || iso >= 640
            if isPaused() { throw AIError.paused }

            // 3. Light and colour. A chosen LUT or edit is stronger than the AI's own taste.
            guard let smallBefore = smallCopy(plain.oriented(turn)), let smallNow = smallCopy(photoNow) else { throw AIError.failed }
            fixer.clearCaches()
            context.clearCaches()
            let hazeBack = giveBack(before: smallBefore, after: smallNow)
            let cube = try toneCube(for: smallNow, insight: insight, stops: hazeBack, strength: table == nil ? insight.subject.tone : 0)

            // 4. Detail, tile by tile. Each tile is blended and coloured at once, so 48 MP fits into memory.
            var amount = min(insight.subject.detail + (isNoisy && insight.subject != .document ? 0.15 : 0), 0.85)
            if ProcessInfo.processInfo.thermalState == .critical { amount = 0 }
            if isLarge { amount *= 0.7 }
            AIFinisher.step?("colour")
            let finished = try makePicture(kept, isLarge: isLarge, model: isNoisy ? "DetailClean" : "DetailSoft", amount: CGFloat(amount),
                                           insight: insight, cube: cube, isPaused: isPaused, progress: progress)
            AIFinisher.step?("detail")
            let picture = CIImage(cgImage: finished)
            if isPaused() { throw AIError.paused }
            guard let data = PhotoGrader.finish(picture, finished: finished, original: photo, properties: plain.properties, table: table, strength: 1,
                                                effects: effects, quality: 0.9, context: context),
                  !isPaused() else { throw isPaused() ? AIError.paused : AIError.failed }
            context.clearCaches()
            AIFinisher.step?("write")
            var words = [insight.subject.rawValue]
            if fixer.lastHaze > 0.03 { words.append("haze removed") }
            if isNoisy { words.append("noise cleaned") }
            let millions = Int((picture.extent.width * picture.extent.height / 1_000_000).rounded())
            words.append("\(millions) MP")
            return Result(data: data, summary: words.joined(separator: ", "), insight: insight)
        }
    }

    /// The picture in memory that the graphics chip can read directly. Otherwise it is copied again for each tile.
    /// An iPhone photo has 8 bits, so that is enough for a very large one.
    private func stored(_ image: CIImage, isExact: Bool) -> Stored? {
        let e = image.extent.integral
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(e.width), Int(e.height), isExact ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        guard let buffer = made else { return nil }
        context.render(image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)), to: buffer,
                       bounds: CGRect(x: 0, y: 0, width: e.width, height: e.height), colorSpace: space)
        return Stored(image: CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space]), buffer: buffer)
    }

    private struct Stored {
        let image: CIImage
        let buffer: CVPixelBuffer
    }

    /// Colours are measured on this one. Blurring the full picture would need a lot of memory.
    private func smallCopy(_ image: CIImage) -> CIImage? {
        let e = image.extent
        let k = min(1, 1024 / max(e.width, e.height))
        return stored(scaled(image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)), by: k), isExact: true)?.image
    }

    private func scaled(_ image: CIImage, by factor: CGFloat) -> CIImage {
        let size = CGRect(x: 0, y: 0, width: (image.extent.width * factor).rounded(.down), height: (image.extent.height * factor).rounded(.down))
        return image.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: factor, kCIInputAspectRatioKey: 1.0]).cropped(to: size)
    }

    // MARK: Detail

    /// A stored picture for reading, colours 0...1.
    private struct Pixels {
        let base: UnsafeMutableRawPointer
        let row: Int, width: Int, height: Int, isHalf: Bool

        init(_ buffer: CVPixelBuffer) {
            base = CVPixelBufferGetBaseAddress(buffer)!
            row = CVPixelBufferGetBytesPerRow(buffer)
            width = CVPixelBufferGetWidth(buffer)
            height = CVPixelBufferGetHeight(buffer)
            isHalf = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBAHalf
        }

        /// Copies a part. Outside of the picture its edge goes on.
        func copy(left: Int, top: Int, size w: Int, _ h: Int, to out: UnsafeMutablePointer<SIMD4<Float>>) {
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let line = base + min(max(top + y, 0), height - 1) * row, to = out + y * w
                if isHalf {
                    let from = line.assumingMemoryBound(to: SIMD4<Float16>.self)
                    for x in 0..<w { to[x] = SIMD4<Float>(from[min(max(left + x, 0), width - 1)]).clamped(lowerBound: .zero, upperBound: .one) }
                } else {
                    let from = line.assumingMemoryBound(to: SIMD4<UInt8>.self)
                    for x in 0..<w {
                        let c = SIMD4<Float>(from[min(max(left + x, 0), width - 1)]) / 255
                        to[x] = SIMD4(c.z, c.y, c.x, 1)
                    }
                }
            }
        }
    }

    /// The photo in twice the size (a large one keeps its size), with the AI's detail and colours.
    /// Everything after the model is plain arithmetic: Core Image without the graphics chip is much slower.
    private func makePicture(_ photo: Stored, isLarge: Bool, model name: String, amount: CGFloat, insight: PhotoInsight, cube: [Float]?,
                             isPaused: () -> Bool, progress: (Double) -> Void) throws -> CGImage {
        let full = photo.buffer
        var half = full
        if isLarge {
            guard let small = stored(scaled(photo.image, by: 0.5), isExact: true)?.buffer else { throw AIError.failed }
            half = small
        }
        CVPixelBufferLockBaseAddress(full, .readOnly)
        CVPixelBufferLockBaseAddress(half, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(half, .readOnly)
            CVPixelBufferUnlockBaseAddress(full, .readOnly)
        }
        let large = Pixels(full), source = Pixels(half)
        let width = source.width, height = source.height
        let t = AIFinisher.tile, p = AIFinisher.margin, step = t - 2 * p, side = t * 2
        let row = width * 2 * 4
        let mask = amount > 0 ? self.mask(insight, amount: Float(amount), width: width, height: height) : nil
        guard width > 0, height > 0, let pixels = malloc(row * height * 2) else { throw AIError.failed }
        let result = Data(bytesNoCopy: pixels, count: row * height * 2, deallocator: .free)     // frees the pixels in every case
        let picture = pixels.assumingMemoryBound(to: SIMD4<UInt8>.self)
        let small = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: t * t), base = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: side * side)
        defer {
            small.deallocate()
            base.deallocate()
        }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, t, t, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &made)
        guard let input = made else { throw AIError.failed }
        for top in stride(from: 0, to: height, by: step) {
            for left in stride(from: 0, to: width, by: step) {
                if isPaused() { throw AIError.paused }
                progress((Double(top / step) + Double(left) / Double(width)) / Double((height + step - 1) / step) * 0.9 + 0.05)
                try autoreleasepool {
                    let columns = min(step, width - left), rows = min(step, height - top)
                    source.copy(left: left - p, top: top - p, size: t, t, to: small)
                    if isLarge {
                        large.copy(left: 2 * (left - p), top: 2 * (top - p), size: side, side, to: base)
                    } else {
                        var from = vImage_Buffer(data: small, height: UInt(t), width: UInt(t), rowBytes: t * 16)
                        var to = vImage_Buffer(data: base, height: UInt(side), width: UInt(side), rowBytes: side * 16)
                        guard vImageScale_ARGBFFFF(&from, &to, nil, vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend)) == kvImageNoError else {
                            throw AIError.failed
                        }
                    }
                    var detail: CVPixelBuffer?
                    if mask != nil {
                        CVPixelBufferLockBaseAddress(input, [])
                        let to = CVPixelBufferGetBaseAddress(input)!, toRow = CVPixelBufferGetBytesPerRow(input)
                        for y in 0..<t {
                            let line = (to + y * toRow).assumingMemoryBound(to: SIMD4<UInt8>.self)
                            for x in 0..<t {
                                let c = small[y * t + x] * 255 + 0.5
                                line[x] = SIMD4(UInt8(c.z), UInt8(c.y), UInt8(c.x), 255)
                            }
                        }
                        CVPixelBufferUnlockBaseAddress(input, [])
                        let features = try MLDictionaryFeatureProvider(dictionary: ["photo": MLFeatureValue(pixelBuffer: input)])
                        guard let output = try predict(name, features).featureValue(for: "detail")?.imageBufferValue,
                              CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_32BGRA else { throw AIError.failed }
                        CVPixelBufferLockBaseAddress(output, .readOnly)
                        detail = output
                    }
                    defer { if let detail { CVPixelBufferUnlockBaseAddress(detail, .readOnly) } }
                    let seen = detail.flatMap { CVPixelBufferGetBaseAddress($0) }, seenRow = detail.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
                    (cube ?? []).withUnsafeBufferPointer { colours in
                        DispatchQueue.concurrentPerform(iterations: rows * 2) { y in
                            let from = base + (y + 2 * p) * side + 2 * p, to = picture + (top * 2 + y) * width * 2 + left * 2
                            let line = seen.map { ($0 + (y + 2 * p) * seenRow).assumingMemoryBound(to: SIMD4<UInt8>.self) + 2 * p }
                            for x in 0..<(columns * 2) {
                                var c = from[x]
                                if let line, let mask {
                                    let d = SIMD4<Float>(line[x]) / 255
                                    c += (SIMD4(d.z, d.y, d.x, 1) - c) * mask.at(left * 2 + x, top * 2 + y)
                                }
                                c.clamp(lowerBound: .zero, upperBound: .one)
                                // An empty list has an address too, so cube itself is asked.
                                if cube != nil, let table = colours.baseAddress { c = AIFinisher.look(up: c, table) }
                                c = c * 255 + 0.5
                                to[x] = SIMD4(UInt8(c.x), UInt8(c.y), UInt8(c.z), 255)
                            }
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: result as CFData),
              let image = CGImage(width: width * 2, height: height * 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { throw AIError.failed }
        return image
    }

    /// One colour through the finished cube, between its points.
    @inline(__always) private static func look(up c: SIMD4<Float>, _ table: UnsafePointer<Float>) -> SIMD4<Float> {
        let n = cubeSize, p = c * Float(n - 1)
        let r = min(Int(p.x), n - 2), g = min(Int(p.y), n - 2), b = min(Int(p.z), n - 2)
        let f = SIMD3(p.x - Float(r), p.y - Float(g), p.z - Float(b))
        return UnsafeRawPointer(table).withMemoryRebound(to: SIMD4<Float>.self, capacity: n * n * n) { t in
            let at = (b * n + g) * n + r, up = n * n
            let low0 = t[at] + (t[at + 1] - t[at]) * f.x, low1 = t[at + n] + (t[at + n + 1] - t[at + n]) * f.x
            let high0 = t[at + up] + (t[at + up + 1] - t[at + up]) * f.x
            let high1 = t[at + up + n] + (t[at + up + n + 1] - t[at + up + n]) * f.x
            let low = low0 + (low1 - low0) * f.y, high = high0 + (high1 - high0) * f.y
            return low + (high - low) * f.z
        }
    }

    /// How much of the AI's detail is used, on a small grid from the top.
    private struct Mask {
        let values: [Float], width: Int, height: Int, stepX: Float, stepY: Float

        @inline(__always) func at(_ x: Int, _ y: Int) -> Float {
            let u = min(max((Float(x) + 0.5) * stepX - 0.5, 0), Float(width - 1)), v = min(max((Float(y) + 0.5) * stepY - 0.5, 0), Float(height - 1))
            let i = min(Int(u), width - 2), j = min(Int(v), height - 2), fx = u - Float(i), fy = v - Float(j)
            return values.withUnsafeBufferPointer { p in
                let k = j * width + i
                let top = p[k] + (p[k + 1] - p[k]) * fx, low = p[k + width] + (p[k + width + 1] - p[k + width]) * fx
                return top + (low - top) * fy
            }
        }
    }

    /// Text is left out, faces get a little less.
    private func mask(_ insight: PhotoInsight, amount: Float, width: Int, height: Int) -> Mask {
        let w = 512, h = max(16, 512 * height / width)
        var values = [Float](repeating: amount, count: w * h)
        func fill(_ box: CGRect, grow: Int, _ value: Float) {
            // Vision counts from the bottom.
            let left = max(Int(box.minX * CGFloat(w)) - grow, 0), right = min(Int(box.maxX * CGFloat(w)) + grow, w - 1)
            let top = max(Int((1 - box.maxY) * CGFloat(h)) - grow, 0), bottom = min(Int((1 - box.minY) * CGFloat(h)) + grow, h - 1)
            guard left <= right, top <= bottom else { return }
            for y in top...bottom { for x in left...right { values[y * w + x] = value } }
        }
        for face in insight.faces { fill(face, grow: 3, min(amount, 0.5)) }
        for text in insight.text { fill(text, grow: 4, 0) }
        for _ in 0..<2 {        // soft edges
            let old = values
            for y in 0..<h {
                for x in 0..<w {
                    var sum: Float = 0
                    for dy in -1...1 { for dx in -1...1 { sum += old[min(max(y + dy, 0), h - 1) * w + min(max(x + dx, 0), w - 1)] } }
                    values[y * w + x] = sum / 9
                }
            }
        }
        return Mask(values: values, width: w, height: h, stepX: Float(w) / Float(width * 2), stepY: Float(h) / Float(height * 2))
    }

    // MARK: Light and colour

    static let cubeSize = 48
    private static let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    private func smallPixels(_ image: CIImage, _ side: Int) -> [SIMD3<Float>] {
        let e = image.extent
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(e.width, e.height)) / Double(side) / 3)
            .transformed(by: CGAffineTransform(scaleX: CGFloat(side) / e.width, y: CGFloat(side) / e.height))
        var values = [SIMD4<Float>](repeating: .zero, count: side * side)
        values.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.render(small, toBitmap: base, rowBytes: side * 16, bounds: CGRect(x: 0, y: 0, width: side, height: side), format: .RGBAf, colorSpace: space)
        }
        return values.map { v in
            let c = SIMD3<Float>(v.x, v.y, v.z)
            return pointwiseMin(pointwiseMax(c, .zero), .one)
        }
    }

    /// Taking off haze makes a photo darker. This many stops bring it back.
    private func giveBack(before: CIImage, after: CIImage) -> Float {
        func middle(_ image: CIImage) -> Float {
            let levels = smallPixels(image, 64).map { log2(max(PhotoPlan.light(($0 * AIFinisher.weights).sum()), 0.0004)) }.sorted()
            return levels[levels.count / 2]
        }
        return min(max(middle(before) - middle(after), 0), 0.8)
    }

    private static func brighter(_ c: SIMD3<Float>, _ stops: Float) -> SIMD3<Float> {
        guard stops > 0.01 else { return c }
        let gain = exp2(stops)
        return SIMD3(min(PhotoPlan.normal(PhotoPlan.light(c.x) * gain), 1), min(PhotoPlan.normal(PhotoPlan.light(c.y) * gain), 1),
                     min(PhotoPlan.normal(PhotoPlan.light(c.z) * gain), 1))
    }

    /// The model looks at a small picture and says how to mix the three tables.
    func toneWeights(_ small: [SIMD3<Float>]) throws -> [Float] {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 256, 256, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &made)
        guard let buffer = made, small.count == 256 * 256 else { throw AIError.failed }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!, row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<256 {
            let line = (base + y * row).assumingMemoryBound(to: UInt8.self)
            for x in 0..<256 {
                let c = small[y * 256 + x]
                line[x * 4] = UInt8(c.z * 255 + 0.5)
                line[x * 4 + 1] = UInt8(c.y * 255 + 0.5)
                line[x * 4 + 2] = UInt8(c.x * 255 + 0.5)
                line[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let features = try MLDictionaryFeatureProvider(dictionary: ["photo": MLFeatureValue(pixelBuffer: buffer)])
        guard let output = try predict("ToneBrain", features).featureValue(for: "weights")?.multiArrayValue, output.count == 3 else {
            throw AIError.failed
        }
        return (0..<3).map { output[$0].floatValue }
    }

    /// One colour through the mixed 33-point table.
    private static func look(up c: SIMD3<Float>, in table: [SIMD3<Float>]) -> SIMD3<Float> {
        let n = 33
        let p = pointwiseMin(pointwiseMax(c, .zero), .one) * Float(n - 1)
        let i = SIMD3<Int>(min(Int(p.x), n - 2), min(Int(p.y), n - 2), min(Int(p.z), n - 2))
        let f = p - SIMD3<Float>(Float(i.x), Float(i.y), Float(i.z))
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> { table[((i.z + b) * n + i.y + g) * n + i.x + r] }
        func line(_ g: Int, _ b: Int) -> SIMD3<Float> {
            let a = at(0, g, b), d = at(1, g, b)
            return a + (d - a) * f.x
        }
        let low0 = line(0, 0), low1 = line(1, 0), high0 = line(0, 1), high1 = line(1, 1)
        let low = low0 + (low1 - low0) * f.y, high = high0 + (high1 - high0) * f.y
        return low + (high - low) * f.z
    }

    private func toneCube(for photo: CIImage, insight: PhotoInsight, stops: Float, strength: Float) throws -> [Float]? {
        let size = 33 * 33 * 33
        guard strength > 0 || stops > 0.01 else { return nil }
        let small = smallPixels(photo, 256).map { AIFinisher.brighter($0, stops) }
        var table: [SIMD3<Float>] = []
        if strength > 0, tables.count == size * 9 {
            let w = try toneWeights(small)
            table.reserveCapacity(size)
            for i in 0..<size {
                var c = SIMD3<Float>.zero
                for k in 0..<3 {
                    let at = (k * size + i) * 3
                    c += SIMD3(tables[at], tables[at + 1], tables[at + 2]) * w[k]
                }
                table.append(pointwiseMin(pointwiseMax(c, .zero), .one))
            }
        }
        func toned(_ c: SIMD3<Float>) -> SIMD3<Float> { table.isEmpty ? c : c + (AIFinisher.look(up: c, in: table) - c) * strength }

        // A face keeps its own brightness and skin colour.
        var gamma: Float = 1, tint = SIMD3<Float>.one
        if !table.isEmpty, let face = insight.faces.max(by: { $0.width < $1.width }) {
            var before: [SIMD3<Float>] = []
            for y in 0..<256 {
                for x in 0..<256 {
                    let u = (CGFloat(x) + 0.5) / 256, v = 1 - (CGFloat(y) + 0.5) / 256
                    if face.insetBy(dx: face.width * 0.15, dy: face.height * 0.1).contains(CGPoint(x: u, y: v)) { before.append(small[y * 256 + x]) }
                }
            }
            if before.count > 8 {
                func middle(_ list: [SIMD3<Float>]) -> SIMD3<Float> {
                    let sorted = list.sorted { ($0 * AIFinisher.weights).sum() < ($1 * AIFinisher.weights).sum() }
                    let part = sorted[(sorted.count / 3)..<max(sorted.count * 2 / 3, sorted.count / 3 + 1)]
                    return part.reduce(.zero, +) / Float(part.count)
                }
                let a = middle(before), b = middle(before.map(toned))
                let la = (a * AIFinisher.weights).sum(), lb = (b * AIFinisher.weights).sum()
                if lb < la, lb > 0.02, la < 0.95 { gamma = min(max(log(la * 1.02) / log(lb), 0.75), 1) }
                if a.y > 0.03, b.y > 0.03, b.x > 0.03, b.z > 0.02 {
                    let red = pow((a.x / a.y) / (b.x / b.y), 0.8), blue = pow((a.z / a.y) / (b.z / b.y), 0.8)
                    tint = SIMD3(min(max(red, 0.9), 1.1), 1, min(max(blue, 0.85), 1.2))
                }
            }
        }

        let n = AIFinisher.cubeSize
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 4)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let start = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(n - 1)
                    let input = AIFinisher.brighter(start, stops)
                    var c = toned(input)
                    // Shadows may get deeper, but they stay open.
                    let was = (input * AIFinisher.weights).sum(), now = max((c * AIFinisher.weights).sum(), 0.0001)
                    let open = min(max(1 - was / 0.45, 0), 1), least = was * (insight.faces.isEmpty ? 0.8 : 0.92)
                    if now < least {
                        // Towards the old colour, so a dark blue does not start to glow.
                        let part = open * min((least - now) / least * 3, 1)
                        c += (input * (least / max(was, 0.0001)) - c) * part
                    }
                    let level = max((c * AIFinisher.weights).sum(), 0.001)
                    if gamma < 1 { c *= pow(level, gamma - 1) }
                    // White stays white, the correction is for skin and everything of that brightness.
                    let part = 1 - level * level * level
                    c *= SIMD3<Float>.one + (tint - SIMD3<Float>.one) * part
                    c = pointwiseMin(pointwiseMax(c, .zero), .one)
                    values += [c.x, c.y, c.z, 1]
                }
            }
        }
        return values
    }
}
