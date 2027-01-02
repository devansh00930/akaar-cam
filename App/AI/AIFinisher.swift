import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import ImageIO
import os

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
        let steps: String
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
    /// Fast mode: the detail model runs on this many tiles at most; the rest gets a fast upscale.
    static let tileLimit = 12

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
    /// `plantLook` is used for leaves and flowers when there is no LUT and no edit.
    func finish(_ photo: Data, fix: LensFix, table: LUTTable?, effects given: PhotoEffects, plantLook: LUTTable? = nil,
                isPaused: () -> Bool = { false }, progress: (Double) -> Void = { _ in }) throws -> Result {
        resetUnits()
        return try autoreleasepool {
            var clock = Date()
            var timings: [String] = []
            var free = Int.max          // the least memory left, in MB
            func lap(_ name: String) {
                let now = Date()
                timings.append(String(format: "%@ %.1f", name, now.timeIntervalSince(clock)))
                #if os(iOS)
                free = min(free, Int(os_proc_available_memory() / 1_000_000))
                #endif
                clock = now
            }
            guard let plain = CIImage(data: photo) else { throw AIError.failed }
            let turn = CGImagePropertyOrientation(rawValue: (plain.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1) ?? .up

            // 1. What is it?
            let insight = PhotoBrain.look(at: plain.oriented(turn), context: context)
            if isPaused() { throw AIError.paused }

            AIFinisher.step?("look")
            lap("look")
            let exif = plain.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 0
            let seconds = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue ?? 0
            // ISO times seconds says how little light there was, for one photo and for a night series.
            // Lamps in the dark look like a sun to the steps below, and opening the shadows would only bring up grain.
            let isNight = iso * seconds >= 25 && insight.subject != .document
            // Made for leaves and flowers close up. A sky would get too dark.
            let isGreen = plantLook != nil && table == nil && given.isEmpty && insight.subject == .plant && !isNight
                && !insight.labels.contains { $0.hasPrefix("sky ") || $0.hasPrefix("blue_sky ") }
            var effects = given
            if isGreen {
                effects.vignette = PhotoEffects.greenVignette
                effects.adapts = true
            }
            // 2. Lens spots and haze, on the picture as the sensor saw it.
            var repair = PhotoRepair(fixer: fixer, fix: fix, dehaze: isNight ? fix.dehaze * 0.6 : max(fix.dehaze, 0.25))
            // A dark portrait has soft shadows of its own, so there the measuring is more careful.
            repair.isStrong = insight.subject != .person && !isNight
            let isLarge = plain.extent.width * plain.extent.height > 16_000_000
            guard let kept = autoreleasepool(invoking: { () -> Stored? in
                fixer.run(plain, repair: repair, isLight: false).flatMap { stored(CIImage(cgImage: $0).oriented(turn), isExact: !isLarge) }
            }) else { throw AIError.failed }
            let photoNow = kept.image
            context.clearCaches()
            if isPaused() { throw AIError.paused }

            AIFinisher.step?("fix")
            lap("fix")
            let noise = fixer.noiseLevel(of: plain)
            // A night series has a high ISO but hardly any grain left.
            let isNoisy = noise > 0.045 || (iso >= 640 && !isNight)
            if isPaused() { throw AIError.paused }

            // 3. Light and colour. A chosen LUT or edit is stronger than the AI's own taste.
            guard let smallBefore = smallCopy(plain.oriented(turn)), let smallNow = smallCopy(photoNow) else { throw AIError.failed }
            fixer.clearCaches()
            context.clearCaches()
            // Direct sun: hard light with a bright sky and deep shadows. Like HDR+ we darken the bright areas,
            // keep the shadows open and hold the colour, instead of giving back all the light and washing it out.
            let sun = isNight || isGreen ? 0 : backlight(smallBefore)
            let hazeBack = giveBack(before: smallBefore, after: smallNow) * (1 - 0.6 * sun)
            var cube = try toneCube(for: smallNow, camera: smallBefore, insight: insight, stops: hazeBack, strength: table == nil && !isGreen ? insight.subject.tone * (isNight ? 0.4 : 1) : 0, sun: sun)
            if table == nil, insight.subject != .document {
                let made = cube ?? AIFinisher.plainCube
                cube = closer(made, before: smallPixels(smallBefore, 128), after: smallPixels(smallNow, 128), sun: sun, haze: fixer.lastHaze)
            }
            let local = sun > 0.03 ? localTone(smallNow, sun: sun) : nil

            // 4. Detail. Only the important tiles run the model; the others get a fast upscale.
            // From grain the model would paint things that are not there, so in the dark it does less.
            var amount = min(insight.subject.detail, 0.85)
            if isNight { amount = min(amount * 0.6, isNoisy ? 0.2 : 0.3) }
            if ProcessInfo.processInfo.thermalState == .critical { amount = 0 }
            if isLarge { amount *= 0.7 }
            AIFinisher.step?("colour")
            lap("colour")
            let (finished, pixels, usedTiles) = try makePicture(kept, isLarge: isLarge, model: isNoisy ? "DetailClean" : "DetailSoft", amount: CGFloat(amount),
                                                        insight: insight, cube: cube, local: local, isPaused: isPaused, progress: progress)
            AIFinisher.step?("detail")
            lap("detail \(usedTiles) tiles")
            // 5. The last touch, like an editor does it. A chosen LUT or edit is stronger.
            let touch = table == nil && effects.isEmpty && !isNight ? retouch(pixels, finished.width, finished.height, insight) : nil
            touch?.apply(to: pixels, width: finished.width, height: finished.height)
            lap("retouch")
            let picture = CIImage(cgImage: finished)
            if isPaused() { throw AIError.paused }
            guard let data = PhotoGrader.finish(picture, finished: finished, original: photo, properties: plain.properties, table: isGreen ? plantLook : table, strength: 1,
                                                effects: effects, quality: 0.9, context: context, pixels: pixels),
                  !isPaused() else { throw isPaused() ? AIError.paused : AIError.failed }
            context.clearCaches()
            AIFinisher.step?("write")
            lap("write")
            var words = [insight.subject.rawValue]
            if fixer.lastHaze > 0.03 { words.append("haze removed") }
            if sun > 0.3 { words.append("sun light") }
            if isNight { words.append("night") }
            if isNoisy { words.append("noise cleaned") }
            if let touch { words.append(touch.note) }
            if isGreen { words.append("lush green") }
            let millions = Int((picture.extent.width * picture.extent.height / 1_000_000).rounded())
            words.append("\(millions) MP")
            if effects.stop > 0 { words.append(PortraitBlur.foundNothing ? "no blur, nothing found to keep sharp" : "portrait") }
            return Result(data: data, summary: words.joined(separator: ", "), insight: insight, steps: timings.joined(separator: ", ") + (free < Int.max ? ", \(free) MB free" : ""))
        }
    }

    private func retouch(_ pixels: UnsafeMutableRawPointer, _ width: Int, _ height: Int, _ insight: PhotoInsight) -> Retouch? {
        guard insight.subject != .document, !insight.isInside else { return nil }
        let copy = Retouch.small(pixels, width: width, height: height)
        if let made = Retouch.sun(copy.values, width: copy.width, height: copy.height, amount: insight.faces.isEmpty ? 1 : 0.65) { return made }
        guard insight.subject == .plant || insight.subject == .food else { return nil }
        // Vision counts from the bottom.
        let found = insight.salient.max { $0.width * $0.height < $1.width * $1.height } ?? CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        return Retouch.bloom(copy.values, width: copy.width, height: copy.height,
                             box: CGRect(x: found.minX, y: 1 - found.maxY, width: found.width, height: found.height))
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

        /// Copies a part. Outside of the picture its edge goes on. A colour cube can be applied at the same time.
        func copy(left: Int, top: Int, size w: Int, _ h: Int, to out: UnsafeMutablePointer<SIMD4<Float>>, cube: UnsafePointer<Float>? = nil) {
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let line = base + min(max(top + y, 0), height - 1) * row, to = out + y * w
                if isHalf {
                    let from = line.assumingMemoryBound(to: SIMD4<Float16>.self)
                    for x in 0..<w {
                        var c = SIMD4<Float>(from[min(max(left + x, 0), width - 1)]).clamped(lowerBound: .zero, upperBound: .one)
                        if let cube { c = AIFinisher.look(up: c, cube); c.clamp(lowerBound: .zero, upperBound: .one) }
                        to[x] = c
                    }
                } else {
                    let from = line.assumingMemoryBound(to: SIMD4<UInt8>.self)
                    for x in 0..<w {
                        var c = SIMD4<Float>(from[min(max(left + x, 0), width - 1)]) / 255
                        c = SIMD4(c.z, c.y, c.x, 1)
                        if let cube { c = AIFinisher.look(up: c, cube); c.clamp(lowerBound: .zero, upperBound: .one) }
                        to[x] = c
                    }
                }
            }
        }
    }

    /// The photo in twice the size (a large one keeps its size), with the AI's detail and colours.
    /// Only the important tiles run the model; the others get a fast upscale. Everything after the model is plain arithmetic:
    /// Core Image without the graphics chip is much slower.
    private func makePicture(_ photo: Stored, isLarge: Bool, model name: String, amount: CGFloat, insight: PhotoInsight, cube: [Float]?,
                             local: LocalTone?, isPaused: () -> Bool, progress: (Double) -> Void) throws -> (CGImage, UnsafeMutableRawPointer, Int) {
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
        guard width > 0, height > 0 else { throw AIError.failed }
        let t = AIFinisher.tile, p = AIFinisher.margin, step = t - 2 * p, side = t * 2
        let tileRows = (height + step - 1) / step, tileCols = (width + step - 1) / step
        let row = width * 2 * 4
        let plan = amount > 0 ? self.makePlan(insight, amount: Float(amount), width: width, height: height,
                                              cols: tileCols, rows: tileRows, step: step) : TilePlan(mask: nil, need: [], count: 0)
        let mask = plan.mask
        guard let pixels = malloc(row * height * 2) else { throw AIError.failed }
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
        // A normal photo with an AI colour cube is coloured once on the small copy: 4x fewer lookups than on 48 MP.
        let preTone = !isLarge && cube != nil
        let applyCube = isLarge && cube != nil
        var used = 0
        for r in 0..<tileRows {
            let top = r * step
            for c in 0..<tileCols {
                let left = c * step
                if isPaused() { throw AIError.paused }
                progress((Double(r) + Double(left) / Double(width)) / Double(tileRows) * 0.9 + 0.05)
                try autoreleasepool {
                    let columns = min(step, width - left), rows = min(step, height - top)
                    if preTone, let cube {
                        cube.withUnsafeBufferPointer { colours in
                            source.copy(left: left - p, top: top - p, size: t, t, to: small, cube: colours.baseAddress)
                        }
                    } else {
                        source.copy(left: left - p, top: top - p, size: t, t, to: small)
                    }
                    if isLarge {
                        large.copy(left: 2 * (left - p), top: 2 * (top - p), size: side, side, to: base)
                    } else {
                        var from = vImage_Buffer(data: small, height: UInt(t), width: UInt(t), rowBytes: t * 16)
                        var to = vImage_Buffer(data: base, height: UInt(side), width: UInt(side), rowBytes: side * 16)
                        guard vImageScale_ARGBFFFF(&from, &to, nil, vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend)) == kvImageNoError else {
                            throw AIError.failed
                        }
                    }
                    let useModel = !plan.need.isEmpty && plan.need[r * tileCols + c] && mask != nil
                    var detail: CVPixelBuffer?
                    if useModel {
                        used += 1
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
                    if useModel, let mask, let seen {
                        mask.values.withUnsafeBufferPointer { points in
                            guard let m = points.baseAddress else { return }
                            let draw: (UnsafePointer<Float>?, LocalTone?, UnsafePointer<Float>?) -> Void = { table, tone, gains in
                                DispatchQueue.concurrentPerform(iterations: rows * 2) { y in
                                    let from = base + (y + 2 * p) * side + 2 * p, to = picture + (top * 2 + y) * width * 2 + left * 2
                                    let line = (seen + (y + 2 * p) * seenRow).assumingMemoryBound(to: SIMD4<UInt8>.self) + 2 * p
                                    let v = (Float(top * 2 + y) + 0.5) / Float(height * 2)
                                    for x in 0..<(columns * 2) {
                                        var c = from[x]
                                        let d = SIMD4<Float>(line[x]) / 255
                                        // In the dark the model has little to see and paints things that are not there.
                                        let seen = min(max((0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z - 0.08) / 0.2, 0), 1)
                                        c += (SIMD4(d.z, d.y, d.x, 1) - c) * (mask.at(left * 2 + x, top * 2 + y, m) * (0.25 + 0.75 * seen))
                                        c.clamp(lowerBound: .zero, upperBound: .one)
                                        if let table {
                                            c = AIFinisher.look(up: c, table)
                                            c.clamp(lowerBound: .zero, upperBound: .one)
                                        }
                                        if let tone, let gains {
                                            let g = tone.gain((Float(left * 2 + x) + 0.5) / Float(width * 2), v, gains)
                                            let level = min(max((0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z) * 255 + 0.5, 0), 255)
                                            let h = tone.high[Int(level)]
                                            c = SIMD4(c.x * g * h, c.y * g * h, c.z * g * h, 1)
                                            c.clamp(lowerBound: .zero, upperBound: .one)
                                        }
                                        c = c * 255 + 0.5
                                        to[x] = SIMD4(UInt8(c.x), UInt8(c.y), UInt8(c.z), 255)
                                    }
                                }
                            }
                            AIFinisher.paint(draw, cube: cube, applyCube: applyCube, local: local)
                        }
                    } else {
                        let draw: (UnsafePointer<Float>?, LocalTone?, UnsafePointer<Float>?) -> Void = { table, tone, gains in
                            DispatchQueue.concurrentPerform(iterations: rows * 2) { y in
                                let from = base + (y + 2 * p) * side + 2 * p, to = picture + (top * 2 + y) * width * 2 + left * 2
                                let v = (Float(top * 2 + y) + 0.5) / Float(height * 2)
                                for x in 0..<(columns * 2) {
                                    var c = from[x]
                                    c.clamp(lowerBound: .zero, upperBound: .one)
                                    if let table { c = AIFinisher.look(up: c, table) }
                                    if let tone, let gains {
                                        let g = tone.gain((Float(left * 2 + x) + 0.5) / Float(width * 2), v, gains)
                                        let level = min(max((0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z) * 255 + 0.5, 0), 255)
                                        let h = tone.high[Int(level)]
                                        c = SIMD4(c.x * g * h, c.y * g * h, c.z * g * h, 1)
                                    }
                                    c.clamp(lowerBound: .zero, upperBound: .one)
                                    c = c * 255 + 0.5
                                    to[x] = SIMD4(UInt8(c.x), UInt8(c.y), UInt8(c.z), 255)
                                }
                            }
                        }
                        AIFinisher.paint(draw, cube: cube, applyCube: applyCube, local: local)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: result as CFData),
              let image = CGImage(width: width * 2, height: height * 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { throw AIError.failed }
        return (image, pixels, used)
    }

    private static func paint(_ draw: (UnsafePointer<Float>?, LocalTone?, UnsafePointer<Float>?) -> Void,
                              cube: [Float]?, applyCube: Bool, local: LocalTone?) {
        if applyCube, let cube {
            cube.withUnsafeBufferPointer { colours in
                if let local {
                    local.values.withUnsafeBufferPointer { gains in draw(colours.baseAddress, local, gains.baseAddress) }
                } else {
                    draw(colours.baseAddress, nil, nil)
                }
            }
        } else if let local {
            local.values.withUnsafeBufferPointer { gains in draw(nil, local, gains.baseAddress) }
        } else {
            draw(nil, nil, nil)
        }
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

        @inline(__always) func at(_ x: Int, _ y: Int, _ p: UnsafePointer<Float>) -> Float {
            let u = min(max((Float(x) + 0.5) * stepX - 0.5, 0), Float(width - 1)), v = min(max((Float(y) + 0.5) * stepY - 0.5, 0), Float(height - 1))
            let i = min(Int(u), width - 2), j = min(Int(v), height - 2), fx = u - Float(i), fy = v - Float(j)
            let k = j * width + i
            let top = p[k] + (p[k + 1] - p[k]) * fx, low = p[k + width] + (p[k + width + 1] - p[k + width]) * fx
            return top + (low - top) * fy
        }
    }

    private struct TilePlan {
        let mask: Mask?
        let need: [Bool]      // rows * cols, true where the detail model should run
        let count: Int
    }

    /// Picks the few important tiles (faces, main subject, middle), leaves text out and fades the detail out at their edge.
    private func makePlan(_ insight: PhotoInsight, amount: Float, width: Int, height: Int, cols: Int, rows: Int, step: Int) -> TilePlan {
        let total = cols * rows
        guard total > 0, amount > 0 else { return TilePlan(mask: nil, need: [], count: 0) }
        let w = 512, h = max(16, 512 * height / width)
        var selected = [Bool](repeating: false, count: total)
        if total <= AIFinisher.tileLimit {
            for i in 0..<total { selected[i] = true }
        } else {
            var boxes: [(CGRect, Float)] = []
            for face in insight.faces { boxes.append((face, 12)) }
            for box in insight.salient.prefix(3) { boxes.append((box, 6)) }
            var scores = [Float](repeating: 0, count: total)
            for r in 0..<rows {
                let top = r * step, ch = min(step, height - top)
                for c in 0..<cols {
                    let left = c * step, cw = min(step, width - left)
                    let rect = CGRect(x: CGFloat(left), y: CGFloat(top), width: CGFloat(cw), height: CGFloat(ch))
                    var score: Float = 0
                    for (box, weight) in boxes {
                        let growX = box.width * CGFloat(width) * 0.08, growY = box.height * CGFloat(height) * 0.08
                        let b = CGRect(x: box.minX * CGFloat(width) - growX, y: (1 - box.maxY) * CGFloat(height) - growY,
                                       width: box.width * CGFloat(width) + 2 * growX, height: box.height * CGFloat(height) + 2 * growY)
                        let hit = rect.intersection(b)
                        if !hit.isNull, !hit.isEmpty {
                            let part = (hit.width * hit.height) / max(b.width * b.height, 1)
                            score += weight * (0.4 + 0.6 * Float(part))
                        }
                    }
                    let dx = (CGFloat(left) + CGFloat(cw) / 2) / CGFloat(width) - 0.5
                    let dy = (CGFloat(top) + CGFloat(ch) / 2) / CGFloat(height) - 0.5
                    score += max(0, 1.5 - 3 * Float(hypot(dx, dy)))
                    scores[r * cols + c] = score
                }
            }
            let order = (0..<total).sorted { scores[$0] > scores[$1] }
            for i in order.prefix(AIFinisher.tileLimit) { selected[i] = true }
        }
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
        for _ in 0..<2 { soft(&values, w, h) }        // soft edges
        if total > AIFinisher.tileLimit {
            var keep = [Float](repeating: 0, count: w * h)
            var inside = [Bool](repeating: false, count: w * h)
            for y in 0..<h {
                let sy = (Float(y) + 0.5) * Float(height) / Float(h)
                let r = min(Int(sy) / step, rows - 1)
                for x in 0..<w {
                    let sx = (Float(x) + 0.5) * Float(width) / Float(w)
                    let c = min(Int(sx) / step, cols - 1)
                    if selected[r * cols + c] { keep[y * w + x] = 1; inside[y * w + x] = true }
                }
            }
            for _ in 0..<4 { soft(&keep, w, h) }
            for i in keep.indices where !inside[i] { keep[i] = 0 }
            // Bring the smallest edge value to zero, so the detail fades out without a line.
            var edge: Float = 1
            for y in 0..<h {
                for x in 0..<w where keep[y * w + x] > 0 {
                    let here = keep[y * w + x]
                    if x == 0 || x == w - 1 || y == 0 || y == h - 1 { edge = min(edge, here) }
                    else if keep[y * w + x - 1] == 0 || keep[y * w + x + 1] == 0 || keep[(y - 1) * w + x] == 0 || keep[(y + 1) * w + x] == 0 {
                        edge = min(edge, here)
                    }
                }
            }
            if edge < 0.98 {
                let span = max(1 - edge, 0.0001)
                for i in keep.indices { keep[i] = keep[i] > 0 ? max(0, (keep[i] - edge) / span) : 0 }
            }
            for i in values.indices { values[i] *= keep[i] }
        }
        var need = [Bool](repeating: false, count: total)
        var count = 0
        for r in 0..<rows {
            let top = r * step, ch = min(step, height - top)
            let y0 = max(0, Int(Float(top) * Float(h) / Float(height)))
            let y1 = min(h, max(y0 + 1, Int(Float(top + ch) * Float(h) / Float(height))))
            for c in 0..<cols {
                let left = c * step, cw = min(step, width - left)
                let x0 = max(0, Int(Float(left) * Float(w) / Float(width)))
                let x1 = min(w, max(x0 + 1, Int(Float(left + cw) * Float(w) / Float(width))))
                var most: Float = 0
                for y in y0..<y1 { for x in x0..<x1 { most = max(most, values[y * w + x]) } }
                if most > 0.005 { need[r * cols + c] = true; count += 1 }
            }
        }
        if count == 0 { return TilePlan(mask: nil, need: need, count: 0) }
        return TilePlan(mask: Mask(values: values, width: w, height: h, stepX: Float(w) / Float(width * 2), stepY: Float(h) / Float(height * 2)),
                        need: need, count: count)
    }

    /// Softens the grid in place with a 3x3 box, edges repeat.
    private func soft(_ values: inout [Float], _ w: Int, _ h: Int) {
        let old = values
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for dy in -1...1 { for dx in -1...1 { sum += old[min(max(y + dy, 0), h - 1) * w + min(max(x + dx, 0), w - 1)] } }
                values[y * w + x] = sum / 9
            }
        }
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
        guard abs(stops) > 0.01 else { return c }
        let gain = exp2(stops)
        return SIMD3(min(PhotoPlan.normal(PhotoPlan.light(c.x) * gain), 1), min(PhotoPlan.normal(PhotoPlan.light(c.y) * gain), 1),
                     min(PhotoPlan.normal(PhotoPlan.light(c.z) * gain), 1))
    }

    /// How much the light is like standing in front of the sun: a bright sky with deep shadows in the same picture.
    private func backlight(_ image: CIImage) -> Float {
        let pixels = smallPixels(image, 96)
        guard !pixels.isEmpty else { return 0 }
        var bright = 0, dark = 0, clipped = 0
        for c in pixels {
            let level = (c * AIFinisher.weights).sum()
            if level > 0.78 { bright += 1 }
            if level < 0.12 { dark += 1 }
            if level > 0.92 { clipped += 1 }
        }
        func smooth(_ x: Float, _ a: Float, _ b: Float) -> Float {
            let t = min(max((x - a) / (b - a), 0), 1)
            return t * t * (3 - 2 * t)
        }
        let n = Float(pixels.count)
        let b = Float(bright) / n, d = Float(dark) / n, h = Float(clipped) / n
        return smooth(b, 0.16, 0.32) * smooth(d, 0.12, 0.26) * (0.55 + 0.45 * smooth(h, 0.001, 0.015))
    }

    /// A small map of how much each place is darkened or opened up, like the local tone mapping of HDR+.
    /// The bright sky and the glare go down, the deep shadows open a little, the local contrast stays.
    private struct LocalTone {
        let values: [Float]      // display gain for the shadows, rows from the top
        let high: [Float]        // display gain for the bright parts, by their own brightness (keeps the white of the sun)
        let cols: Int, rows: Int

        @inline(__always) func gain(_ u: Float, _ v: Float, _ p: UnsafePointer<Float>) -> Float {
            let fx = min(max(u, 0), 1) * Float(cols - 1), fy = min(max(v, 0), 1) * Float(rows - 1)
            let x = min(Int(fx), cols - 2), y = min(Int(fy), rows - 2)
            let tx = fx - Float(x), ty = fy - Float(y), k = y * cols + x
            let top = p[k] + (p[k + 1] - p[k]) * tx, low = p[k + cols] + (p[k + cols + 1] - p[k + cols]) * tx
            return top + (low - top) * ty
        }
    }

    private func localTone(_ image: CIImage, sun: Float) -> LocalTone? {
        let e = image.extent
        guard e.width > 16, e.height > 16 else { return nil }
        let cols = 64
        let rows = max(2, min(64, Int((Float(cols) * Float(e.height / e.width)).rounded())))
        let moved = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(e.width, e.height)) / Double(cols) * 0.5)
            .transformed(by: CGAffineTransform(scaleX: CGFloat(cols) / e.width, y: CGFloat(rows) / e.height))
        var raw = [SIMD4<Float>](repeating: .zero, count: cols * rows)
        raw.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.render(moved, toBitmap: base, rowBytes: cols * 16, bounds: CGRect(x: 0, y: 0, width: cols, height: rows),
                           format: .RGBAf, colorSpace: space)
        }
        let levels = raw.map { v -> Float in
            min(max(0.2126 * v.x + 0.7152 * v.y + 0.0722 * v.z, 0), 1)
        }
        // Edge-keeping blur (guided filter), so the map follows the edge between sky and wall and makes no light line.
        let radius = 4, eps: Float = 0.008
        let grid = Grid(levels, cols, rows)
        let mean = grid.boxed(radius)
        let square = Grid(levels.map { $0 * $0 }, cols, rows).boxed(radius)
        var slope = levels, offset = levels
        for i in levels.indices {
            let change = max(square.values[i] - mean.values[i] * mean.values[i], 0)
            slope[i] = change / (change + eps)
            offset[i] = mean.values[i] * (1 - slope[i])
        }
        let softA = Grid(slope, cols, rows).boxed(radius)
        let softB = Grid(offset, cols, rows).boxed(radius)
        let base = (0..<levels.count).map { softA.values[$0] * levels[$0] + softB.values[$0] }
        func smooth(_ x: Float, _ a: Float, _ b: Float) -> Float {
            let t = min(max((x - a) / (b - a), 0), 1)
            return t * t * (3 - 2 * t)
        }
        // The shadows open from the small map. The bright parts go down by their own light, so no line shows
        // at the edge of the sky. The sun itself stays white.
        let values = base.map { level -> Float in
            let deep = 0.5 * (1 - smooth(level, 0.12, 0.35))
            return pow(2, sun * deep / 2.2)
        }
        let high = (0..<256).map { i -> Float in
            let level = Float(i) / 255
            let stops = -1.1 * smooth(level, 0.42, 0.78) * (1 - smooth(level, 0.90, 1.0))
            return pow(2, sun * stops / 2.2)
        }
        return LocalTone(values: values, high: high, cols: cols, rows: rows)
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

    private func toneCube(for photo: CIImage, camera: CIImage, insight: PhotoInsight, stops: Float, strength: Float, sun: Float) throws -> [Float]? {
        let size = 33 * 33 * 33
        guard strength > 0 || stops > 0.01 || sun > 0.02 else { return nil }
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
            // The skin of the camera photo is the right one: haze removal already makes it a little green.
            var before: [SIMD3<Float>] = [], real: [SIMD3<Float>] = []
            let own = smallPixels(camera, 256)
            for y in 0..<256 {
                for x in 0..<256 {
                    let u = (CGFloat(x) + 0.5) / 256, v = 1 - (CGFloat(y) + 0.5) / 256
                    if face.insetBy(dx: face.width * 0.15, dy: face.height * 0.1).contains(CGPoint(x: u, y: v)) {
                        before.append(small[y * 256 + x])
                        real.append(own[y * 256 + x])
                    }
                }
            }
            if before.count > 8 {
                func middle(_ list: [SIMD3<Float>]) -> SIMD3<Float> {
                    let sorted = list.sorted { ($0 * AIFinisher.weights).sum() < ($1 * AIFinisher.weights).sum() }
                    let part = sorted[(sorted.count / 3)..<max(sorted.count * 2 / 3, sorted.count / 3 + 1)]
                    return part.reduce(.zero, +) / Float(part.count)
                }
                let a = middle(real), b = middle(before.map(toned))
                let la = (a * AIFinisher.weights).sum(), lb = (b * AIFinisher.weights).sum()
                if lb < la, lb > 0.02, la < 0.95 { gamma = min(max(log(min(la * 1.05, 0.97)) / log(lb), 0.75), 1) }
                if a.y > 0.03, b.y > 0.03, b.x > 0.03, b.z > 0.02 {
                    let red = pow((a.x / a.y) / (b.x / b.y), 0.95), blue = pow((a.z / a.y) / (b.z / b.y), 0.95)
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
                    if sun > 0.02 {
                        // Hard light: the light comes down a little and the colours stay strong. The local map does the rest.
                        c = AIFinisher.brighter(c, -0.42 * sun)
                        let level = max((c * AIFinisher.weights).sum(), 0.001)
                        c = SIMD3(level + (c.x - level) * (1 + 0.08 * sun), level + (c.y - level) * (1 + 0.08 * sun),
                                  level + (c.z - level) * (1 + 0.08 * sun))
                    }
                    // Shadows may get deeper, but they stay open. In hard sun they may go deeper, like deep blacks in HDR+.
                    // This runs after the sun darkening, so the shadows are not crushed by it.
                    let was = (input * AIFinisher.weights).sum(), now = max((c * AIFinisher.weights).sum(), 0.0001)
                    let open = min(max(1 - was / 0.45, 0), 1)
                    let least = was * (insight.faces.isEmpty ? 0.8 + 0.12 * sun : 0.92)
                    if now < least {
                        // Towards the old colour, so a dark blue does not start to glow.
                        let part = open * min((least - now) / least * 3, 1)
                        c += (input * (least / max(was, 0.0001)) - c) * part
                    }
                    // Last, so the colour model can not undo it: white stays white, dark places keep their own colour
                    // (no purple shadows), the colour does not grow too much and skin stays warm.
                    if !table.isEmpty {
                        c = AIFinisher.natural(c, from: input, isPerson: insight.subject == .person, sun: sun)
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

    private static let plainCube: [Float] = {
        let n = cubeSize, k = 1 / Float(n - 1)
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 4)
        for b in 0..<n { for g in 0..<n { for r in 0..<n { values += [Float(r) * k, Float(g) * k, Float(b) * k, 1] } } }
        return values
    }()

    /// Brings light and colour back towards the photo from the camera, which Apple has already balanced. Haze removal and the colour
    /// model together made shadows black, leaves too green and pale petals white. Measured next to the iPhone's photos of the same scene.
    /// `before` and `after` are the same places without and with the haze removal.
    func closer(_ cube: [Float], before: [SIMD3<Float>], after: [SIMD3<Float>], sun: Float, haze: Float = 0) -> [Float] {
        let w = AIFinisher.weights
        let now = cube.withUnsafeBufferPointer { p in
            after.map { c -> SIMD3<Float> in
                let v = AIFinisher.look(up: SIMD4(c, 1), p.baseAddress!)
                return SIMD3(v.x, v.y, v.z).clamped(lowerBound: .zero, upperBound: .one)
            }
        }
        guard now.count == before.count, now.count > 500 else { return cube }
        let was = before.map { ($0 * w).sum() }, level = now.map { ($0 * w).sum() }
        let sortedWas = was.sorted(), sortedNow = level.sorted()

        // Light: shadows open up again, bright parts do not go above the camera's.
        // Where much haze was taken off, the dark parts of the old photo were partly haze.
        let open = 0.88 - 0.5 * min(haze, 0.24)
        var xs: [Float] = [0], ys: [Float] = [0]
        for part in [0.02, 0.08, 0.18, 0.30, 0.45, 0.60, 0.75, 0.88, 0.96] {
            let i = Int(part * Double(sortedNow.count - 1)), x = sortedNow[i], y = sortedWas[i]
            var to = x
            if part < 0.5 { if x < 0.5 { to = max(x, min(y * open, x * 2.6)) } }
            else if x > y, y > 0.55 { to = x + (y - x) * 0.6 * (1 - sun) }
            if x > xs.last! + 0.012 {
                xs.append(x)
                ys.append(max(to, ys.last! + 0.006))
            }
        }
        if xs.last! < 0.97 { xs.append(1); ys.append(max(1, ys.last!)) }
        func curve(_ x: Float) -> Float {
            guard let i = xs.firstIndex(where: { $0 > x }), i > 0 else { return xs.count > 1 && x < xs.last! ? x : max(x, 0) }
            return ys[i - 1] + (ys[i] - ys[i - 1]) * (x - xs[i - 1]) / (xs[i] - xs[i - 1])
        }

        // Colour: how strong it is at each brightness, and no colour cast in the shadows.
        let steps = 12
        var strength = [Float?](repeating: nil, count: steps), shift = [SIMD3<Float>](repeating: .zero, count: steps)
        for s in 0..<steps {
            let middle = 0.04 + 0.92 * Float(s) / Float(steps - 1)
            var sum: Float = 0, a: Float = 0, b: Float = 0, move = SIMD3<Float>.zero
            for i in now.indices where abs(level[i] - middle) < 0.2 {
                let d = (level[i] - middle) / 0.07, part = exp(-d * d)
                let mine = now[i] - SIMD3(repeating: level[i]), theirs = before[i] - SIMD3(repeating: was[i])
                sum += part
                a += part * (mine * mine).sum().squareRoot()
                b += part * (theirs * theirs).sum().squareRoot()
                move += (theirs - mine) * part
            }
            guard sum > 12 else { continue }
            a /= sum
            b /= sum
            let k = 1 + ((b * 1.06 + 0.002) / (a + 0.002) - 1) * 0.8
            strength[s] = min(max(k, 0.65), middle < 0.3 ? 1 : 1.5)
            shift[s] = move / sum * 0.7 * min(max((0.5 - middle) / 0.2, 0), 1)
        }
        let known = strength.indices.filter { strength[$0] != nil }
        guard !known.isEmpty else { return cube }
        for s in 0..<steps where strength[s] == nil {
            let near = known.min { abs($0 - s) < abs($1 - s) }!
            strength[s] = strength[near]! > 1 && s < 4 ? 1 : strength[near]
            shift[s] = .zero
        }

        var out = cube
        for i in stride(from: 0, to: out.count, by: 4) {
            let c = SIMD3(out[i], out[i + 1], out[i + 2]), l = (c * w).sum(), new = curve(l)
            let gain = min(new / max(l, 0.004), 2.6)
            let at = min(max((l - 0.04) / 0.92, 0), 1) * Float(steps - 1), s = min(Int(at), steps - 2), f = at - Float(s)
            let k = strength[s]! + (strength[s + 1]! - strength[s]!) * f, move = shift[s] + (shift[s + 1] - shift[s]) * f
            // Black itself has no colour to shift.
            var colour = (c - SIMD3(repeating: l)) * k * (1 + (gain - 1) * 0.25) + move * min(l / 0.04, 1)
            colour -= SIMD3(repeating: (colour * w).sum())
            let v = SIMD3(repeating: new) + colour
            for j in 0..<3 { out[i + j] = min(max(v[j], 0), 1) }
        }
        return out
    }

    /// Keeps the colour model from overdoing it. Measured next to the iPhone's own photos: it made white grey, the sky pale,
    /// colours a third stronger and dark places purple.
    static func natural(_ made: SIMD3<Float>, from input: SIMD3<Float>, isPerson: Bool = false, sun: Float = 0) -> SIMD3<Float> {
        func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
            let t = min(max((x - a) / (b - a), 0), 1)
            return t * t * (3 - 2 * t)
        }
        let was = (input * weights).sum(), now = (made * weights).sum()
        var light = now + (min(now, was) - now) * smooth(0.28, 0.6, was) * 0.8       // bright places do not get brighter
        // White stays white. In hard sun only the sun itself and the clipped white come back, so the sky can stay deeper.
        let white = smooth(0.85, 0.98, was) * (1 - 0.65 * sun)
        light += (max(was, light) - light) * white
        let own = input - SIMD3(repeating: was)
        var colour = made - SIMD3(repeating: now)
        colour += (own - colour) * (1 - smooth(0.08, 0.32, was))                     // dark places keep their own colour
        let before = (own * own).sum().squareRoot(), after = (colour * colour).sum().squareRoot()
        let limit = before * 1.1 + 0.004
        if after > limit { colour *= (limit + (after - limit) * 0.35) / after }
        if isPerson, was > 0.02 {
            // Skin that gets brighter keeps its warmth.
            let warm = own * min(max(light / was, 1), 1.25)
            if after < (warm * warm).sum().squareRoot() * 0.97 { colour += (warm - colour) * 0.75 }
        }
        return SIMD3(repeating: light) + colour
    }
}
