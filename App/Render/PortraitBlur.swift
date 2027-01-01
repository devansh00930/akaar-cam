import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Vision

/// The background blur of Portrait photos. Distance comes from the depth picture inside the photo, clean edges from Apple Vision.
/// Without depth the subject alone decides. Plain arithmetic, so it also works while the app is closed.
enum PortraitBlur {
    static let stops: [Float] = [16, 11, 8, 5.6, 4, 2.8, 2, 1.4]

    /// Radius of the blur circle, as a part of the longer side of the photo.
    static func radius(_ stop: Float) -> Float { 0.031 / max(stop, 1) }

    /// The same blur for the live picture, see BackdropMaker (radius 2 + 14 * amount at 480 pixels).
    static func previewAmount(_ stop: Float) -> Float { min(max((radius(stop) * 480 - 2) / 14, 0.02), 1) }

    private static let lock = NSLock()
    private static var last = ""
    /// What the last photo was blurred with, for the problem report.
    static var note: String {
        get { lock.lock(); defer { lock.unlock() }; return last }
        set { lock.lock(); last = newValue; lock.unlock() }
    }

    /// The last photo has no blur, because there was nothing to keep sharp.
    static var foundNothing: Bool { note.contains("nothing found") }

    /// One value per point, rows from the top.
    struct Grid {
        var values: [Float]
        let width: Int, height: Int

        init(_ width: Int, _ height: Int, _ value: Float = 0) {
            self.width = width
            self.height = height
            values = [Float](repeating: value, count: width * height)
        }

        /// 0...1 from the top left
        func at(_ u: Float, _ v: Float) -> Float {
            let x = min(max(u * Float(width) - 0.5, 0), Float(width - 1)), y = min(max(v * Float(height) - 0.5, 0), Float(height - 1))
            let i = min(Int(x), max(width - 2, 0)), j = min(Int(y), max(height - 2, 0)), r = min(i + 1, width - 1), b = min(j + 1, height - 1)
            let fx = x - Float(i), fy = y - Float(j)
            let top = values[j * width + i] * (1 - fx) + values[j * width + r] * fx
            let low = values[b * width + i] * (1 - fx) + values[b * width + r] * fx
            return top + (low - top) * fy
        }

        func resized(_ w: Int, _ h: Int) -> Grid {
            if w == width, h == height { return self }
            var out = Grid(w, h)
            for y in 0..<h { for x in 0..<w { out.values[y * w + x] = at((Float(x) + 0.5) / Float(w), (Float(y) + 0.5) / Float(h)) } }
            return out
        }

        /// Average of a square, edges repeat.
        func boxed(_ r: Int) -> Grid {
            guard r > 0 else { return self }
            var side = self, out = self
            let part = 1 / Float(2 * r + 1), w = width, h = height
            for y in 0..<h {
                var sum: Float = 0
                for x in -r...r { sum += values[y * w + min(max(x, 0), w - 1)] }
                for x in 0..<w {
                    side.values[y * w + x] = sum * part
                    sum += values[y * w + min(x + r + 1, w - 1)] - values[y * w + max(x - r, 0)]
                }
            }
            var sums = [Float](repeating: 0, count: w)
            for y in -r...r { let k = min(max(y, 0), h - 1) * w; for x in 0..<w { sums[x] += side.values[k + x] } }
            for y in 0..<h {
                let add = min(y + r + 1, h - 1) * w, drop = max(y - r, 0) * w
                for x in 0..<w {
                    out.values[y * w + x] = sums[x] * part
                    sums[x] += side.values[add + x] - side.values[drop + x]
                }
            }
            return out
        }

        func map(_ change: (Float) -> Float) -> Grid {
            var out = self
            for i in values.indices { out.values[i] = change(values[i]) }
            return out
        }

        func with(_ other: Grid, _ change: (Float, Float) -> Float) -> Grid {
            var out = self
            for i in values.indices { out.values[i] = change(values[i], other.values[i]) }
            return out
        }

        var mean: Float { values.reduce(0, +) / Float(max(values.count, 1)) }
    }

    // MARK: The whole job

    /// `picture` is upright, `original` the file from the camera with the depth in it.
    /// `own` are the pixels of `picture` when they may be changed in place. A copy of 48 MP would need 190 MB more.
    /// `focus` is where the user tapped, 0...1 on the picture as the sensor sees it. nil when there is nothing to tell apart.
    static func apply(_ picture: CGImage, original: Data, stop: Float, focus: SIMD2<Float>?, avoidsGraphics: Bool,
                      into own: UnsafeMutableRawPointer? = nil) -> CGImage? {
        let width = picture.width, height = picture.height, row = width * 4
        guard stop > 0, width > 64, height > 64, let space = picture.colorSpace else { return nil }
        let info = CGImageAlphaInfo.noneSkipLast.rawValue
        let k = min(1, 2048 / Float(max(width, height)))
        let w = Int(Float(width) * k), h = Int(Float(height) * k)
        guard let smallContext = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return nil }
        smallContext.interpolationQuality = .high
        smallContext.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let small = smallContext.makeImage(), let bytes = smallContext.data?.assumingMemoryBound(to: SIMD4<UInt8>.self) else { return nil }

        let source = CGImageSourceCreateWithData(original as CFData, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }
        let turn = CGImagePropertyOrientation(rawValue: (properties?[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1) ?? .up
        let depth = source.flatMap { self.depth(in: $0, turn: turn) }
        let point = focus.map { upright($0, turn) }

        // Clean edges
        var grey = Grid(w, h)
        for i in 0..<(w * h) { let c = bytes[i]; grey.values[i] = (0.3 * Float(c.x) + 0.6 * Float(c.y) + 0.1 * Float(c.z)) / 255 }
        let found = subject(small, source: source, turn: turn, point: point, avoidsGraphics: avoidsGraphics)
        let mask = found.mask.map { refined($0.resized(w, h), by: grey) }
        guard mask != nil || depth != nil else {
            note = "portrait: nothing found"
            return nil
        }
        let plan = self.plan(mask: mask, depth: depth?.resized(w, h), point: point ?? found.face, width: w, height: h)
        note = "portrait f/\(stop): depth \(depth.map { "\($0.width)x\($0.height)" } ?? "no"), subject \(found.name)" + String(format: ", strength %.2f", plan.strength)

        let most = radius(stop) * Float(max(w, h)) * plan.strength
        guard most > 0.6 else { return nil }
        let soft = blurred(bytes, plan.part, keep: plan.keep, hold: plan.hold, most: most)

        // Over the photo in full size
        let isOwn = own != nil && picture.bytesPerRow == row
        guard let pixels = isOwn ? own : malloc(row * height) else { return nil }
        let data = isOwn ? Data() : Data(bytesNoCopy: pixels, count: row * height, deallocator: .free)
        if !isOwn {
            guard let full = CGContext(data: pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row, space: space, bitmapInfo: info) else { return nil }
            full.interpolationQuality = .none
            full.setBlendMode(.copy)
            full.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let out = pixels.assumingMemoryBound(to: SIMD4<UInt8>.self)
        let stepX = Float(w) / Float(width), stepY = Float(h) / Float(height)
        soft.withUnsafeBufferPointer { soft in
            let from = soft.baseAddress!
            DispatchQueue.concurrentPerform(iterations: height) { y in
                let v = min(max((Float(y) + 0.5) * stepY - 0.5, 0), Float(h - 1)), j = min(Int(v), h - 2), fy = v - Float(j)
                let a = from + j * w, b = a + w, to = out + y * width
                var seed = UInt32(truncatingIfNeeded: y &* 7919 &+ 1) | 1
                for x in 0..<width {
                    let u = min(max((Float(x) + 0.5) * stepX - 0.5, 0), Float(w - 1)), i = min(Int(u), w - 2), fx = u - Float(i)
                    // Colours times their amount, so sharp points do not mix in.
                    let top = a[i] + (a[i + 1] - a[i]) * fx, low = b[i] + (b[i + 1] - b[i]) * fx
                    let c = top + (low - top) * fy
                    guard c.w > 0.004 else { continue }
                    seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                    let grain = (Float(seed & 1023) / 1023 - 0.5) * 2.4 * c.w      // no bands in smooth areas
                    var s = SIMD4<Float>(to[x])
                    s = s * (1 - c.w) + SIMD4(c.x, c.y, c.z, 0) * 255 + SIMD4(grain, grain, grain, 0) + 0.5
                    s.clamp(lowerBound: .zero, upperBound: SIMD4(repeating: 255))
                    to[x] = SIMD4(UInt8(s.x), UInt8(s.y), UInt8(s.z), 255)
                }
            }
        }
        if isOwn { return picture }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A point on the sensor picture, moved to the upright one. Mirrored pictures are from the front camera, there taps do not count.
    static func upright(_ p: SIMD2<Float>, _ turn: CGImagePropertyOrientation) -> SIMD2<Float> {
        switch turn {
        case .right: return SIMD2(1 - p.y, p.x)
        case .down: return SIMD2(1 - p.x, 1 - p.y)
        case .left: return SIMD2(p.y, 1 - p.x)
        default: return p
        }
    }

    // MARK: How much blur where

    struct Plan {
        var part: Grid          // 0 sharp ... 1 full blur
        var keep: Grid          // the subject, stays sharp
        var hold: Grid          // how much its colours stay out of the background
        var strength: Float     // a wall right behind the subject blurs less than a far one
    }

    static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func plan(mask: Grid?, depth: Grid?, point: SIMD2<Float>?, width w: Int, height h: Int) -> Plan {
        guard let depth else {
            let keep = mask ?? Grid(w, h, 1)
            return Plan(part: Grid(w, h, 1), keep: keep, hold: keep.boxed(max(w, h) / 500).map { min($0 * 4, 1) }, strength: 1)
        }
        // Which distance is sharp?
        var near: [Float] = []
        if let point {
            for y in -6...6 { for x in -6...6 { near.append(depth.at(point.x + Float(x) * 0.004, point.y + Float(y) * 0.004)) } }
        } else if let mask {
            for i in stride(from: 0, to: w * h, by: 31) where mask.values[i] > 0.8 { near.append(depth.values[i]) }
        }
        if near.count < 20 {
            near = []
            for y in stride(from: h * 2 / 5, to: h * 3 / 5, by: 7) { for x in stride(from: w * 2 / 5, to: w * 3 / 5, by: 7) { near.append(depth.values[y * w + x]) } }
        }
        near.sort()
        let sharp = near[near.count / 2]
        let all = stride(from: 0, to: w * h, by: 61).map { depth.values[$0] }.sorted()
        let far = max(all[all.count * 3 / 100], 0)
        let span = max(sharp - far, abs(sharp) * 0.06, 0.0001)

        var clean = depth
        if let mask {
            // Depth is coarse. Right beside the subject it still says "near", so the background's own distance is used there.
            let r = max(w, h) / 90
            let wide = mask.boxed(r).map { min($0 * 5, 1) }
            let outside = wide.map { 1 - $0 }
            let sum = depth.with(outside) { $0 * $1 }.boxed(r * 3), count = outside.boxed(r * 3)
            for i in clean.values.indices where wide.values[i] > 0.01 && count.values[i] > 0.02 {
                let part = wide.values[i] * (1 - mask.values[i])
                clean.values[i] += (sum.values[i] / count.values[i] - clean.values[i]) * part
            }
        }
        var part = Grid(w, h), keep = Grid(w, h), hold = Grid(w, h)
        let around = mask?.boxed(max(w, h) / 500)
        for i in 0..<(w * h) {
            let d = (sharp - clean.values[i]) / span
            let behind = min(max(d - 0.1, 0) / 0.9, 1)
            let before = min(max((clean.values[i] - sharp) / max(span, sharp * 0.25) - 0.2, 0) * 0.8, 1)
            part.values[i] = max(behind, before)
            // A second person far behind is not kept sharp.
            // Slowly, because one near face can also reach far back.
            if let mask, let around {
                let stays = 1 - smooth(0.4, 0.95, max((sharp - depth.values[i]) / span, before))
                keep.values[i] = mask.values[i] * stays
                hold.values[i] = min(around.values[i] * 4, 1) * stays
            }
        }
        let ratio = (sharp - far) / max(abs(sharp), 0.0001)
        return Plan(part: part.boxed(2), keep: keep, hold: hold, strength: min(max(ratio / 0.35, mask == nil ? 0.15 : 0.4), 1))
    }

    /// Follows the edges in the photo, for hair and leaves.
    static func refined(_ mask: Grid, by grey: Grid) -> Grid {
        let r = max(grey.width, grey.height) / 250, few: Float = 0.0006
        let meanI = grey.boxed(r), meanP = mask.boxed(r)
        let ip = grey.with(mask) { $0 * $1 }.boxed(r), ii = grey.map { $0 * $0 }.boxed(r)
        var a = Grid(grey.width, grey.height), b = a
        for i in a.values.indices {
            let spread = ii.values[i] - meanI.values[i] * meanI.values[i]
            a.values[i] = (ip.values[i] - meanI.values[i] * meanP.values[i]) / (spread + few)
            b.values[i] = meanP.values[i] - a.values[i] * meanI.values[i]
        }
        let slope = a.boxed(r), base = b.boxed(r)
        var out = mask
        for i in out.values.indices {
            let v = slope.values[i] * grey.values[i] + base.values[i]
            // Far away from an edge the mask itself is right.
            let edge = min(meanP.values[i], 1 - meanP.values[i]) * 12
            out.values[i] += (smooth(0.12, 0.88, v) - out.values[i]) * min(max(edge, 0), 1)
        }
        return out
    }

    // MARK: Blur

    /// Real blur circles, larger where the distance is larger. The subject gives no colour to the background.
    /// Returns colour times amount, and the amount.
    static func blurred(_ bytes: UnsafePointer<SIMD4<UInt8>>, _ part: Grid, keep: Grid, hold: Grid, most: Float) -> [SIMD4<Float>] {
        let w = part.width, h = part.height, line = w + 1
        let light = (0..<256).map { v -> Float in
            let x = Float(v) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        let back = (0...4096).map { v -> Float in
            let x = (Float(v) / 4096) * (Float(v) / 4096)
            return x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        // Sums along each row, so a circle needs only its two ends per row.
        var sums = [SIMD4<Float>](repeating: .zero, count: line * h)
        var out = [SIMD4<Float>](repeating: .zero, count: w * h)
        sums.withUnsafeMutableBufferPointer { sums in
            let to = sums.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                var sum = SIMD4<Float>.zero
                for x in 0..<w {
                    let i = y * w + x, c = bytes[i]
                    let rgb = SIMD3(light[Int(c.x)], light[Int(c.y)], light[Int(c.z)])
                    // What is sharp must not leak out. Lamps and sparkles get stronger circles.
                    var weight = (1 - hold.values[i]) * smooth(0.02, 0.3, part.values[i])
                    weight *= 1 + 3 * smooth(0.75, 1, rgb.max())
                    weight += 0.0005
                    sum += SIMD4(rgb * weight, weight)
                    to[y * line + x + 1] = sum
                }
            }
        }
        sums.withUnsafeBufferPointer { sums in
            let from = sums.baseAddress!
            out.withUnsafeMutableBufferPointer { out in
                let to = out.baseAddress!
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        let i = y * w + x, r = most * part.values[i]
                        let amount = (1 - keep.values[i]) * smooth(0.4, 1.8, r)
                        guard amount > 0.003 else { continue }
                        var sum = SIMD4<Float>.zero
                        let reach = Int(r)
                        for dy in max(-reach, -y)...min(reach, h - 1 - y) {
                            let half = (r * r - Float(dy * dy)).squareRoot() + 0.5
                            let left = max(Float(x) + 0.5 - half, 0), right = min(Float(x) + 0.5 + half, Float(w))
                            let row = from + (y + dy) * line
                            let i0 = min(Int(left), w - 1), i1 = min(Int(right), w - 1)
                            sum += row[i1] + (row[i1 + 1] - row[i1]) * (right - Float(i1))
                            sum -= row[i0] + (row[i0 + 1] - row[i0]) * (left - Float(i0))
                        }
                        let c = sum / max(sum.w, 0.00001)
                        func shown(_ v: Float) -> Float { back[Int(min(max(v, 0), 1).squareRoot() * 4096)] }
                        to[i] = SIMD4(shown(c.x) * amount, shown(c.y) * amount, shown(c.z) * amount, amount)
                    }
                }
            }
        }
        return out
    }

    // MARK: Reading

    /// How near everything is (1 / distance), upright. Holes are filled with the farthest value.
    static func depth(in source: CGImageSource, turn: CGImagePropertyOrientation) -> Grid? {
        for type in [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth] {
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any],
                  let data = try? AVDepthData(fromDictionaryRepresentation: info) else { continue }
            let map = data.applyingExifOrientation(turn).converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
            guard var grid = grid(map) else { continue }
            let good = grid.values.filter { $0.isFinite && $0 > 0 }
            guard good.count > grid.values.count / 4, let low = good.min(), let high = good.max(), high - low > 0.0001 else { continue }
            for i in grid.values.indices where !grid.values[i].isFinite || grid.values[i] <= 0 { grid.values[i] = low }
            return grid.boxed(1)
        }
        return nil
    }

    static func grid(_ buffer: CVPixelBuffer) -> Grid? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let type = CVPixelBufferGetPixelFormatType(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        var out = Grid(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        guard out.width > 1, out.height > 1, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let isByte = type == kCVPixelFormatType_OneComponent8
        guard isByte || type == kCVPixelFormatType_OneComponent32Float || type == kCVPixelFormatType_DisparityFloat32 else { return nil }
        for y in 0..<out.height {
            let line = base + y * row
            for x in 0..<out.width {
                out.values[y * out.width + x] = isByte ? Float(line.assumingMemoryBound(to: UInt8.self)[x]) / 255 : line.assumingMemoryBound(to: Float.self)[x]
            }
        }
        return out
    }

    /// The person or the thing that stays sharp, 0...1.
    private static func subject(_ picture: CGImage, source: CGImageSource?, turn: CGImagePropertyOrientation, point: SIMD2<Float>?,
                                avoidsGraphics: Bool) -> (mask: Grid?, face: SIMD2<Float>?, name: String) {
        let handler = VNImageRequestHandler(cgImage: picture)
        var face: SIMD2<Float>?
        let faces = VNDetectFaceRectanglesRequest()
        PhotoBrain.avoidGraphics(faces, avoidsGraphics)
        try? handler.perform([faces])
        if let box = (faces.results ?? []).map(\.boundingBox).max(by: { $0.width < $1.width }), box.width > 0.03 {
            face = SIMD2(Float(box.midX), Float(1 - box.midY))
        }

        var people: Grid?, name = "person"
        if let source, let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypePortraitEffectsMatte) as? [AnyHashable: Any],
           let matte = try? AVPortraitEffectsMatte(fromDictionaryRepresentation: info) {
            people = grid(matte.applyingExifOrientation(turn).mattingImage)
            name = "person, matte"
        }
        if people.map({ $0.mean < 0.01 }) ?? true {
            let request = VNGeneratePersonSegmentationRequest()
            request.qualityLevel = .accurate
            request.outputPixelFormat = kCVPixelFormatType_OneComponent8
            PhotoBrain.avoidGraphics(request, avoidsGraphics)
            try? handler.perform([request])
            people = request.results?.first.flatMap { grid($0.pixelBuffer) }
            name = "person"
        }
        // A tap beside the person means something else.
        if let people, people.mean > 0.01, point.map({ people.at($0.x, $0.y) > 0.4 }) ?? true { return (people, face, name) }

        let things = VNGenerateForegroundInstanceMaskRequest()
        PhotoBrain.avoidGraphics(things, avoidsGraphics)
        try? handler.perform([things])
        guard let seen = things.results?.first, !seen.allInstances.isEmpty else {
            let isPerson = (people?.mean ?? 0) > 0.01 && point == nil
            return (isPerson ? people : nil, face, "none")
        }
        // The thing at the tap, or in the middle, or all of them.
        var chosen = seen.allInstances
        let labels = seen.instanceMask
        if CVPixelBufferLockBaseAddress(labels, .readOnly) == kCVReturnSuccess {
            if let base = CVPixelBufferGetBaseAddress(labels), CVPixelBufferGetPixelFormatType(labels) == kCVPixelFormatType_OneComponent8 {
                let p = point ?? SIMD2(0.5, 0.5), w = CVPixelBufferGetWidth(labels), h = CVPixelBufferGetHeight(labels)
                let x = min(max(Int(p.x * Float(w)), 0), w - 1), y = min(max(Int(p.y * Float(h)), 0), h - 1)
                let label = Int((base + y * CVPixelBufferGetBytesPerRow(labels)).assumingMemoryBound(to: UInt8.self)[x])
                if label > 0, seen.allInstances.contains(label) { chosen = IndexSet(integer: label) }
                else if point != nil { chosen = [] }
            }
            CVPixelBufferUnlockBaseAddress(labels, .readOnly)
        }
        guard !chosen.isEmpty, let mask = try? seen.generateScaledMaskForImage(forInstances: chosen, from: handler) else { return (nil, nil, "none at the tap") }
        return (grid(mask), nil, "thing")
    }
}
