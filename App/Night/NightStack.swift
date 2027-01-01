import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// A picture with one value per point, in memory that several threads can use.
final class Plane {
    let width: Int, height: Int
    let values: UnsafeMutablePointer<Float>

    init(_ width: Int, _ height: Int) {
        self.width = width
        self.height = height
        values = .allocate(capacity: width * height)
        values.initialize(repeating: 0, count: width * height)
    }

    deinit { values.deallocate() }

    static func rows(_ count: Int, _ work: (Int) -> Void) {
        let part = 16
        DispatchQueue.concurrentPerform(iterations: (count + part - 1) / part) { n in
            for y in (n * part)..<min((n + 1) * part, count) { work(y) }
        }
    }

    /// Half the size, average of four points.
    func half() -> Plane {
        let out = Plane(width / 2, height / 2), w = width, from = values, to = out.values, hw = out.width
        Plane.rows(out.height) { y in
            let a = from + 2 * y * w, b = a + w, o = to + y * hw
            for x in 0..<hw { o[x] = (a[2 * x] + a[2 * x + 1] + b[2 * x] + b[2 * x + 1]) * 0.25 }
        }
        return out
    }

    /// Average of a square, edges repeat.
    func soft(_ r: Int) -> Plane {
        let side = Plane(width, height), out = Plane(width, height), w = width, h = height, part = 1 / Float(2 * r + 1)
        let from = values, mid = side.values, to = out.values
        Plane.rows(h) { y in
            let a = from + y * w, o = mid + y * w
            var sum: Float = 0
            for x in -r...r { sum += a[min(max(x, 0), w - 1)] }
            for x in 0..<w {
                o[x] = sum * part
                sum += a[min(x + r + 1, w - 1)] - a[max(x - r, 0)]
            }
        }
        Plane.rows(h) { y in
            let o = to + y * w
            for k in -r...r {
                let a = mid + min(max(y + k, 0), h - 1) * w
                for x in 0..<w { o[x] += a[x] }
            }
            for x in 0..<w { o[x] *= part }
        }
        return out
    }
}

/// How long and how sensitive the photos of a series are.
struct NightPlan {
    private(set) var seconds: Double, iso: Float                // long photos
    private(set) var shortSeconds: Double, shortISO: Float      // one darker photo in each group, for lamps
    let count: Int, groups: Int                                 // long photos in a group
    let wanted: Float

    var light: Float { Float(seconds) * iso }
    var note: String {
        String(format: "light %.0f, %d x (%d at %.3f s ISO %.0f + %.3f s ISO %.0f)", wanted, groups, count, seconds, iso, shortSeconds, shortISO)
    }

    /// `wanted` is ISO times seconds for the right light, `hand` the longest time that stays sharp in a hand. `most` photos fit into one group.
    init?(wanted: Float, hand: Double, isResting: Bool, iso range: ClosedRange<Float>, seconds times: ClosedRange<Double>, most: Int) {
        guard most >= 3, wanted.isFinite, wanted > 0, range.lowerBound > 0 else { return nil }
        self.wanted = wanted
        count = min(most, 4) - 1
        groups = most >= 4 && wanted < 120 ? 2 : 3
        // Steps of 1/100 s: lamps on 50 Hz mains flicker in that time, and other times give stripes.
        func even(_ t: Double) -> Double { max((t * 100).rounded(.down) / 100, 0.01) }
        let longest = min(isResting ? min(hand * 4, 0.5) : hand, times.upperBound)
        seconds = max(even(min(longest, Double(wanted / range.lowerBound))), times.lowerBound)
        // More than this is only the same picture made brighter, that is better done after putting them together.
        iso = min(max(wanted / Float(seconds), range.lowerBound), min(range.upperBound, 5000))
        let less = Float(seconds) * iso / 8
        shortSeconds = max(even(min(Double(less / max(iso / 2, range.lowerBound)), seconds)), times.lowerBound)
        shortISO = min(max(less / Float(shortSeconds), range.lowerBound), range.upperBound)
        if Float(shortSeconds) * shortISO > less * 1.5 {
            shortISO = range.lowerBound
            shortSeconds = max(Double(less / shortISO), times.lowerBound)
        }
    }
}

/// One photo of a night series, copied out of the camera's memory.
final class NightFrame {
    let width: Int, height: Int
    let light: Float                        // ISO times seconds
    fileprivate let is709: Bool, isP3: Bool
    private let bytes: UnsafeMutablePointer<UInt8>      // luma, then blue and red by turns in half the size
    private let isFull: Bool

    init?(_ buffer: CVPixelBuffer, light: Float) {
        let type = CVPixelBufferGetPixelFormatType(buffer), isFull = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard isFull || type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, light > 0,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer) / 2 * 2, h = CVPixelBufferGetHeight(buffer) / 2 * 2
        guard w >= 256, h >= 256, let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let rowY = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), rowC = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        width = w
        height = h
        self.light = light
        self.isFull = isFull
        bytes = .allocate(capacity: w * h * 3 / 2)
        for j in 0..<h { memcpy(bytes + j * w, y + j * rowY, w) }
        for j in 0..<(h / 2) { memcpy(bytes + (h + j) * w, c + j * rowC, w) }
        let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        is709 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        let colours = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String
        isP3 = colours == (kCVImageBufferColorPrimaries_P3_D65 as String)
    }

    deinit { bytes.deallocate() }

    /// 0...1
    fileprivate func luma() -> Plane {
        let out = Plane(width, height), w = width, from = bytes, to = out.values
        let scale: Float = isFull ? 1 / 255 : 1 / 219, low: Float = isFull ? 0 : 16
        Plane.rows(height) { y in for x in y * w..<(y + 1) * w { to[x] = (Float(from[x]) - low) * scale } }
        return out
    }

    /// Half the size, around 0. 0 is blue, 1 is red.
    fileprivate func colour(_ n: Int) -> Plane {
        let out = Plane(width / 2, height / 2), w = width / 2, from = bytes + width * height + n, to = out.values
        let scale: Float = isFull ? 1 / 255 : 1 / 224
        Plane.rows(height / 2) { y in for x in y * w..<(y + 1) * w { to[x] = (Float(from[2 * x]) - 128) * scale } }
        return out
    }
}

/// Puts a series of night photos together: less grain, more light, and lamps that are not burnt out.
/// What moves is taken from one photo only, so it does not become a ghost. Plain arithmetic, so it can be tested anywhere.
enum NightStack {
    struct Result {
        let pixels: Data                // RGBA, 16 bits each
        let width: Int, height: Int
        let isP3: Bool
        let reference: Int              // the photo that the others were moved to
        let note: String
    }

    private static let tilesX = 16, tilesY = 12

    static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func light(_ v: Float) -> Float { v <= 0.04045 ? max(v, 0) / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
    static func shown(_ v: Float) -> Float { v <= 0.0031308 ? max(v, 0) * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055 }

    // MARK: Where did everything move to?

    /// Half, quarter, eighth and sixteenth of the size.
    private static func pyramid(_ p: Plane) -> [Plane] {
        var all = [p.half()]
        for _ in 0..<3 { all.append(all.last!.half()) }
        return all
    }

    /// Average difference of two pictures in a window, `move` in points of this size.
    private static func difference(_ a: Plane, _ b: Plane, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ dx: Int, _ dy: Int, _ step: Int) -> Float {
        let left = max(x0, -dx, 0), right = min(x1, a.width - dx, a.width), top = max(y0, -dy, 0), bottom = min(y1, a.height - dy, a.height)
        guard right - left > step * 3, bottom - top > step * 3 else { return .infinity }
        var sum: Float = 0, count: Float = 0
        for y in stride(from: top, to: bottom, by: step) {
            let p = a.values + y * a.width, q = b.values + (y + dy) * b.width + dx
            for x in stride(from: left, to: right, by: step) { sum += abs(p[x] - q[x]) }
            count += Float((right - left + step - 1) / step)
        }
        return sum / count
    }

    /// For each tile: how far the same thing is away in `b`, in points of the full size.
    private static func moves(from a: [Plane], to b: [Plane], isRough: Bool) -> [SIMD2<Float>] {
        // The whole picture first, on the smallest copies.
        var best = (cost: Float.infinity, x: 0, y: 0)
        let s = a[3], around = 20
        let edgeX = s.width / 10, edgeY = s.height / 10
        for dy in -around...around {
            for dx in -around...around {
                let cost = difference(s, b[3], edgeX, edgeY, s.width - edgeX, s.height - edgeY, dx, dy, 2) * (1 + 0.002 * Float(abs(dx) + abs(dy)))
                if cost < best.cost { best = (cost, dx, dy) }
            }
        }
        var field = [SIMD2<Float>](repeating: SIMD2(Float(best.x), Float(best.y)) * 16, count: tilesX * tilesY)
        for level in isRough ? [3, 2] : [3, 2, 1] {
            let p = a[level - 1], q = b[level - 1], size = Float(1 << level), reach = level == 3 ? 3 : 2, step = level == 1 ? 3 : level == 2 ? 2 : 1
            let old = field
            var found = field
            found.withUnsafeMutableBufferPointer { out in
                let to = out.baseAddress!
                DispatchQueue.concurrentPerform(iterations: tilesX * tilesY) { n in
                    let tx = n % tilesX, ty = n / tilesX
                    let tw = Float(p.width) / Float(tilesX), th = Float(p.height) / Float(tilesY)
                    let x0 = Int((Float(tx) - 0.35) * tw), x1 = Int((Float(tx) + 1.35) * tw), y0 = Int((Float(ty) - 0.35) * th), y1 = Int((Float(ty) + 1.35) * th)
                    let start = old[n] / size, sx = Int(start.x.rounded()), sy = Int(start.y.rounded()), side = 2 * reach + 1
                    var costs = [Float](repeating: .infinity, count: side * side), least = Float.infinity, most: Float = 0, at = reach * side + reach
                    for j in 0..<side {
                        for i in 0..<side {
                            let dx = i - reach, dy = j - reach
                            let cost = difference(p, q, max(x0, 0), max(y0, 0), min(x1, p.width), min(y1, p.height), sx + dx, sy + dy, step)
                                * (1 + 0.004 * Float(abs(dx) + abs(dy)))
                            costs[j * side + i] = cost
                            if cost < least { least = cost; at = j * side + i }
                            if cost.isFinite { most = max(most, cost) }
                        }
                    }
                    // A plain wall fits everywhere, so there the larger picture decides.
                    guard least.isFinite, most > least * 1.06 + 0.0002 else { return }
                    let i = at % side, j = at / side
                    var v = SIMD2(Float(sx + i - reach), Float(sy + j - reach))
                    func between(_ l: Float, _ m: Float, _ r: Float) -> Float {
                        let bend = l - 2 * m + r
                        return l.isFinite && r.isFinite && bend > 1e-6 ? min(max((l - r) / (2 * bend), -0.5), 0.5) : 0
                    }
                    if i > 0, i < side - 1 { v.x += between(costs[at - 1], least, costs[at + 1]) }
                    if j > 0, j < side - 1 { v.y += between(costs[at - side], least, costs[at + side]) }
                    to[n] = v * size
                }
            }
            field = calmed(found)
        }
        return field
    }

    /// The middle one of the neighbours, so a single wrong tile does not count.
    private static func calmed(_ field: [SIMD2<Float>]) -> [SIMD2<Float>] {
        var out = field
        for y in 0..<tilesY {
            for x in 0..<tilesX {
                var xs: [Float] = [], ys: [Float] = []
                for j in max(y - 1, 0)...min(y + 1, tilesY - 1) {
                    for i in max(x - 1, 0)...min(x + 1, tilesX - 1) { xs.append(field[j * tilesX + i].x); ys.append(field[j * tilesX + i].y) }
                }
                xs.sort()
                ys.sort()
                out[y * tilesX + x] = SIMD2(xs[xs.count / 2], ys[ys.count / 2])
            }
        }
        return out
    }

    /// `p` moved so that it lies over the reference. Outside of it the value is -9.
    private static func moved(_ p: Plane, _ field: [SIMD2<Float>], size: Float) -> Plane {
        let out = Plane(p.width, p.height), w = p.width, h = p.height, from = p.values, to = out.values
        field.withUnsafeBufferPointer { f in
            Plane.rows(h) { y in
                var line = [SIMD2<Float>](repeating: .zero, count: tilesX)
                let v = min(max((Float(y) + 0.5) * Float(tilesY) / Float(h) - 0.5, 0), Float(tilesY - 1)), j = min(Int(v), tilesY - 2), fy = v - Float(j)
                for i in 0..<tilesX { line[i] = (f[j * tilesX + i] * (1 - fy) + f[(j + 1) * tilesX + i] * fy) / size }
                let o = to + y * w, scale = Float(tilesX) / Float(w)
                line.withUnsafeBufferPointer { line in
                    for x in 0..<w {
                        let u = min(max((Float(x) + 0.5) * scale - 0.5, 0), Float(tilesX - 1)), i = min(Int(u), tilesX - 2)
                        let d = line[i] + (line[i + 1] - line[i]) * (u - Float(i))
                        let px = Float(x) + d.x, py = Float(y) + d.y
                        guard px >= 0, py >= 0, px < Float(w - 1), py < Float(h - 1) else { o[x] = -9; continue }
                        let ix = Int(px), iy = Int(py), fx = px - Float(ix), gy = py - Float(iy)
                        let a = from + iy * w + ix, b = a + w
                        let top = a[0] + (a[1] - a[0]) * fx, low = b[0] + (b[1] - b[0]) * fx
                        o[x] = top + (low - top) * gy
                    }
                }
            }
        }
        return out
    }

    /// Usual difference at each brightness (16 steps), from points where most of the picture is the same.
    private static func grain(_ a: Plane, _ b: Plane, by light: Plane? = nil) -> [Float] {
        var found = [[Float]](repeating: [], count: 16)
        for y in stride(from: 3, to: a.height, by: 7) {
            for x in stride(from: 3, to: a.width, by: 7) {
                let p = a.values[y * a.width + x], q = b.values[y * a.width + x]
                if q > -1 { found[min(max(Int((light.map { $0.values[y * a.width + x] * 2 } ?? p + q) * 8), 0), 15)].append(abs(p - q)) }
            }
        }
        var out = [Float](repeating: -1, count: 16)
        for i in 0..<16 where found[i].count > 60 { out[i] = found[i].sorted()[found[i].count / 2] / 0.6745 }
        let known = out.indices.filter { out[$0] >= 0 }
        for i in 0..<16 where out[i] < 0 { out[i] = known.min { abs($0 - i) < abs($1 - i) }.map { out[$0] } ?? 0.01 }
        return out.map { max($0, 0.0015) }
    }

    /// The part of all points that is not brighter than each of 256 values.
    private static func steps(_ p: Plane) -> [Float] {
        var count = [Float](repeating: 0, count: 256), all: Float = 0
        for i in stride(from: 0, to: p.width * p.height, by: 37) { count[Int(min(max(p.values[i], 0), 1) * 255)] += 1; all += 1 }
        var sum: Float = 0
        return count.map { sum += $0; return sum / all }
    }

    @inline(__always) private static func at(_ table: UnsafePointer<Float>, _ v: Float) -> Float {
        let x = min(max(v * 16 - 0.5, 0), 15), i = min(Int(x), 14)
        return table[i] + (table[i + 1] - table[i]) * (x - Float(i))
    }

    // MARK: Together

    /// `wanted` is the light (ISO times seconds) that would expose the scene right.
    static func merge(_ frames: [NightFrame], wanted: Float) -> Result? {
        guard let first = frames.first, frames.allSatisfy({ $0.width == first.width && $0.height == first.height }) else { return nil }
        let w = first.width, h = first.height, hw = w / 2, hh = h / 2
        let full = frames.map(\.light).max()!
        let long = frames.indices.filter { frames[$0].light > full * 0.6 }, short = frames.indices.filter { frames[$0].light <= full * 0.6 }
        guard long.count >= 2 else { return nil }

        // The sharpest of the first ones is the one that the others follow.
        var pyramids = [Int: [Plane]]()
        for i in long { autoreleasepool { pyramids[i] = pyramid(frames[i].luma()) } }
        func sharpness(_ i: Int) -> Float {
            let p = pyramids[i]![1]
            var sum: Float = 0
            for y in stride(from: 2, to: p.height - 2, by: 2) {
                let a = p.values + y * p.width
                for x in stride(from: 2, to: p.width - 2, by: 2) { let d = a[x + 1] - a[x - 1], e = a[x + p.width] - a[x - p.width]; sum += d * d + e * e }
            }
            return sum
        }
        let chosen = long.prefix(4).max { sharpness($0) < sharpness($1) }!, base = frames[chosen], basePyramid = pyramids[chosen]!
        let baseSoft = basePyramid[0].soft(1), baseLuma = base.luma(), baseBlue = base.colour(0).soft(2), baseRed = base.colour(1).soft(2)

        let luma = base.luma(), blue = base.colour(0), red = base.colour(1), count = Plane(hw, hh)
        count.values.update(repeating: 1, count: hw * hh)

        var fine: [Float]?, coarse: [Float]?, farthest: Float = 0, used: Float = 0
        for i in long where i != chosen {
            autoreleasepool {
                let field = moves(from: basePyramid, to: pyramids[i]!, isRough: false)
                farthest = max(farthest, field.map { ($0 * $0).sum().squareRoot() }.max() ?? 0)
                let other = moved(frames[i].luma(), field, size: 1)
                let soft = moved(pyramids[i]![0].soft(1), field, size: 2)
                let b = moved(frames[i].colour(0), field, size: 2), r = moved(frames[i].colour(1), field, size: 2)
                let usual = grain(baseSoft, soft)
                if coarse == nil { coarse = usual; fine = grain(baseLuma, other) }

                // Much more difference than grain can make means that something moved. It may have the same light, so the colour counts too.
                let trust = Plane(hw, hh), softBlue = b.soft(2), softRed = r.soft(2)
                let usualBlue = grain(baseBlue, softBlue, by: baseSoft), usualRed = grain(baseRed, softRed, by: baseSoft)
                let usualColour = zip(usualBlue, usualRed).map { max($0, $1) }
                usual.withUnsafeBufferPointer { usual in
                    usualColour.withUnsafeBufferPointer { usualColour in
                    Plane.rows(hh) { y in
                        for x in y * hw..<(y + 1) * hw {
                            let p = baseSoft.values[x], q = soft.values[x]
                            let sigma = at(usual.baseAddress!, p)
                            let own = at(usualColour.baseAddress!, p), d = max(abs(baseBlue.values[x] - softBlue.values[x]), abs(baseRed.values[x] - softRed.values[x]))
                            trust.values[x] = q < -1 ? 0 : (1 - smooth(2.4 * sigma, 4.8 * sigma + 0.008, abs(p - q))) * (1 - smooth(3 * own, 6 * own + 0.008, d))
                        }
                    }
                    }
                }
                // A moving thing may look the same as the background in some places. The points around tell.
                let around = trust.soft(9)
                Plane.rows(hh) { y in for x in y * hw..<(y + 1) * hw { trust.values[x] *= smooth(0.45, 0.85, around.values[x]) } }
                let weight = trust.soft(2)
                Plane.rows(h) { y in
                    let o = luma.values + y * w, a = other.values + y * w, k = weight.values + (y / 2) * hw, t = trust.values + (y / 2) * hw
                    for x in 0..<w where a[x] > -1 { o[x] += a[x] * min(k[x / 2], t[x / 2]) }
                }
                Plane.rows(hh) { y in
                    for x in y * hw..<(y + 1) * hw where b.values[x] > -1 {
                        let k = min(weight.values[x], trust.values[x])
                        blue.values[x] += b.values[x] * k
                        red.values[x] += r.values[x] * k
                        count.values[x] += k
                    }
                }
                pyramids[i] = nil
            }
        }
        // At the outer edge a photo may have no luma but still chroma. The difference is one point, so the same count serves both.
        Plane.rows(h) { y in
            let o = luma.values + y * w, k = count.values + (y / 2) * hw
            for x in 0..<w { o[x] /= k[x / 2] }
        }
        Plane.rows(hh) { y in
            for x in y * hw..<(y + 1) * hw {
                blue.values[x] /= count.values[x]
                red.values[x] /= count.values[x]
            }
        }
        for i in 0..<(hw * hh) { used += count.values[i] }
        used /= Float(hw * hh)

        clean(luma, count, fine: fine!, coarse: coarse!)
        cleanColour(blue, red, luma.half())

        // Lamps come from the darker photos.
        var dark: (luma: Plane, blue: Plane, red: Plane)?, times: Float = 1
        if !short.isEmpty {
            let ratio = full / frames[short[0]].light
            let baseSteps = steps(baseLuma)
            let l = Plane(w, h), b = Plane(hw, hh), r = Plane(hw, hh), n = Plane(w, h)
            for i in short.prefix(3) {
                let own = frames[i].luma(), bright = Plane(w, h), from = own.values
                // Made as bright as the others, only to find out how it moved. The camera has its own curve, so the same part
                // of all points has to be darker than a value here and there.
                let ownSteps = steps(own)
                var same = [Float](repeating: 0, count: 256), j = 0
                for k in 0..<256 {
                    while j < 255, baseSteps[j] < ownSteps[k] { j += 1 }
                    same[k] = Float(j) / 255
                }
                same.withUnsafeBufferPointer { same in
                    Plane.rows(h) { y in for x in y * w..<(y + 1) * w { bright.values[x] = same[Int(min(max(from[x], 0), 1) * 255)] } }
                }
                let field = moves(from: basePyramid, to: pyramid(bright), isRough: true)
                let a = moved(own, field, size: 1), mb = moved(frames[i].colour(0), field, size: 2), mr = moved(frames[i].colour(1), field, size: 2)
                Plane.rows(h) { y in
                    for x in y * w..<(y + 1) * w where a.values[x] > -1 { l.values[x] += a.values[x]; n.values[x] += 1 }
                }
                Plane.rows(hh) { y in
                    for x in y * hw..<(y + 1) * hw where mb.values[x] > -1 { b.values[x] += mb.values[x]; r.values[x] += mr.values[x] }
                }
            }
            Plane.rows(hh) { y in
                for x in 0..<hw {
                    let k = max(n.values[2 * y * w + 2 * x], 1)
                    b.values[y * hw + x] /= k
                    r.values[y * hw + x] /= k
                }
            }
            Plane.rows(h) { y in for x in y * w..<(y + 1) * w { l.values[x] = n.values[x] > 0 ? l.values[x] / n.values[x] : -9 } }
            // The dark photos have much grain. Only real edges stay, like the wire of a lamp.
            let calm = l.soft(2)
            Plane.rows(h) { y in
                for x in y * w..<(y + 1) * w where l.values[x] > -1 && calm.values[x] > -0.1 {
                    let d = l.values[x] - calm.values[x], n: Float = 0.03
                    l.values[x] = calm.values[x] + d * (d * d / (d * d + n * n))
                }
            }
            dark = (l, b.soft(2), r.soft(2))
            // How much brighter the long photos really are, from places that are bright but not burnt out.
            var found: [Float] = []
            for y in stride(from: 5, to: h, by: 11) {
                for x in stride(from: 5, to: w, by: 11) {
                    let a = baseSoft.values[min(y / 2, hh - 1) * hw + min(x / 2, hw - 1)], d = l.values[y * w + x]
                    if a > 0.62, a < 0.85, d > 0.02 { found.append(light(a) / light(d)) }
                }
            }
            found.sort()
            times = found.count > 150 ? min(max(found[found.count / 2], ratio * 0.2), ratio * 1.6) : ratio
        }

        let gain = min(max(wanted / full, 1), 4)
        let pixels = developed(luma, blue, red, dark: dark, times: times, gain: gain, is709: base.is709)
        let note = String(format: "%d + %d photos, %.1f used, moved up to %.0f px, grain %.3f, gain %.1f, lamps %.1f", long.count, short.count, used, farthest, fine![3], gain, times)
        return Result(pixels: pixels, width: w, height: h, isP3: base.isP3, reference: chosen, note: note)
    }

    /// Takes off the grain that is left. Where something moved fewer photos were used, so there it takes off more.
    private static func clean(_ luma: Plane, _ count: Plane, fine: [Float], coarse: [Float]) {
        let w = luma.width, hw = count.width
        let one = luma.soft(1), two = one.soft(2), three = two.soft(4)
        fine.withUnsafeBufferPointer { fine in
            coarse.withUnsafeBufferPointer { coarse in
                Plane.rows(luma.height) { y in
                    let n = count.values + (y / 2) * hw
                    for i in 0..<w {
                        let x = y * w + i, v = two.values[x], k = 1 / max(n[min(i / 2, hw - 1)], 1).squareRoot()
                        // The differences were measured between two photos.
                        let f = at(fine.baseAddress!, v) * 0.71 * k, c = at(coarse.baseAddress!, v) * 0.71 * k
                        let d1 = luma.values[x] - one.values[x], d2 = one.values[x] - two.values[x], d3 = two.values[x] - three.values[x]
                        let n1 = 1.5 * f, n2 = 1.3 * max(c, f * 0.35), n3 = 0.9 * c
                        let s1 = d1 * d1 / (d1 * d1 + n1 * n1), s2 = d2 * d2 / (d2 * d2 + n2 * n2), s3 = d3 * d3 / (d3 * d3 + n3 * n3)
                        // A little crisper than before: moving the photos made them softer.
                        luma.values[x] = three.values[x] + d3 * s3 + d2 * s2 * 1.1 + d1 * s1 * 1.35
                    }
                }
            }
        }
    }

    /// Colour grain is large and ugly. It goes along the edges of the light picture (guided filter).
    private static func cleanColour(_ blue: Plane, _ red: Plane, _ guide: Plane) {
        let w = guide.width, h = guide.height, r = 6, few: Float = 0.0006
        func times(_ a: Plane, _ b: Plane) -> Plane {
            let out = Plane(w, h)
            Plane.rows(h) { y in for x in y * w..<(y + 1) * w { out.values[x] = a.values[x] * b.values[x] } }
            return out
        }
        let mean = guide.soft(r), square = times(guide, guide).soft(r)
        for colour in [blue, red] {
            let own = colour.soft(r), both = times(guide, colour).soft(r), a = Plane(w, h), b = Plane(w, h)
            Plane.rows(h) { y in
                for x in y * w..<(y + 1) * w {
                    let m = mean.values[x]
                    a.values[x] = (both.values[x] - m * own.values[x]) / (square.values[x] - m * m + few)
                    b.values[x] = own.values[x] - a.values[x] * m
                }
            }
            let sa = a.soft(r), sb = b.soft(r)
            Plane.rows(h) { y in
                for x in y * w..<(y + 1) * w {
                    let calm = sa.values[x] * guide.values[x] + sb.values[x]
                    // Small coloured things like a red light differ much more than grain does.
                    let d = colour.values[x] - calm, keep = smooth(0.02, 0.07, abs(d))
                    colour.values[x] = calm + d * keep
                }
            }
        }
    }

    // MARK: Light

    private static func developed(_ luma: Plane, _ blue: Plane, _ red: Plane, dark: (luma: Plane, blue: Plane, red: Plane)?, times: Float,
                                  gain: Float, is709: Bool) -> Data {
        let w = luma.width, h = luma.height, hw = blue.width, hh = blue.height
        let row = w * 8
        var pixels = Data(count: row * h)

        // Brightness tables, because powers are slow.
        let toLight = (0...1024).map { light(Float($0) / 1024) }, toShown = (0...2048).map { v in shown(Float(v) / 2048 * Float(v) / 2048) }
        let kr: Float = is709 ? 0.2126 : 0.299, kb: Float = is709 ? 0.0722 : 0.114, kg = 1 - kr - kb

        func colour(_ y: Float, _ b: Float, _ r: Float, _ table: UnsafePointer<Float>) -> SIMD3<Float> {
            let red = y + 2 * (1 - kr) * r, blue = y + 2 * (1 - kb) * b, green = (y - kr * red - kb * blue) / kg
            let c = (SIMD3(red, green, blue).clamped(lowerBound: .zero, upperBound: .one)) * 1024
            return SIMD3(table[Int(c.x)], table[Int(c.y)], table[Int(c.z)])
        }
        func half(_ p: Plane, _ x: Int, _ y: Int) -> Float {
            let u = min(max((Float(x) - 0.5) / 2, 0), Float(hw - 1)), v = min(max((Float(y) - 0.5) / 2, 0), Float(hh - 1))
            let i = min(Int(u), hw - 2), j = min(Int(v), hh - 2), fx = u - Float(i), fy = v - Float(j), a = p.values + j * hw + i
            let top = a[0] + (a[1] - a[0]) * fx, low = a[hw] + (a[hw + 1] - a[hw]) * fx
            return top + (low - top) * fy
        }
        /// Light of the scene, 1 is white in the long photos.
        func scene(_ x: Int, _ y: Int, _ table: UnsafePointer<Float>) -> SIMD3<Float> {
            let i = y * w + x, v = luma.values[i], c = colour(v, half(blue, x, y), half(red, x, y), table)
            guard let dark, v > 0.6, dark.luma.values[i] > -1 else { return c }
            let d = colour(dark.luma.values[i], half(dark.blue, x, y), half(dark.red, x, y), table) * times
            let part = smooth(0.84, 0.97, shown(c.max()))
            return c + (d - c) * part
        }

        // How bright are the lamps, and how dark is the darkest place?
        var high: [Float] = [], low: [Float] = []
        toLight.withUnsafeBufferPointer { t in
            for y in stride(from: 8, to: h - 8, by: 9) {
                for x in stride(from: 8, to: w - 8, by: 9) {
                    let c = scene(x, y, t.baseAddress!) * gain
                    high.append(c.max())
                    low.append(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z)
                }
            }
        }
        high.sort()
        low.sort()
        let white = max(high[min(Int(Double(high.count) * 0.9992), high.count - 1)], 1)
        // Night stays night: the sky gets really dark again.
        let black = min(low[low.count / 50] * 0.6, 0.004)
        // Up to the middle nothing changes, above it everything up to the lamps has to fit in.
        let knee: Float = 0.32
        var bend: Float = 0
        if white > 1.02 {
            var a: Float = 0.001, b: Float = 400
            for _ in 0..<50 {
                let k = (a * b).squareRoot()
                if (1 - knee) * k / logf(1 + k * (white - knee)) < 1 { a = k } else { b = k }
            }
            bend = (a * b).squareRoot()
        }
        let most = bend > 0 ? (1 - knee) / logf(1 + bend * (white - knee)) : 1

        pixels.withUnsafeMutableBytes { out in
        let out = out.baseAddress!
        toLight.withUnsafeBufferPointer { t in
            toShown.withUnsafeBufferPointer { s in
                Plane.rows(h) { y in
                    let line = (out + y * row).assumingMemoryBound(to: SIMD4<UInt16>.self)
                    for x in 0..<w {
                        var c = scene(x, y, t.baseAddress!) * gain
                        c = (c - SIMD3(repeating: black)) * (1 / (1 - black))
                        let v = c.max()
                        if bend > 0, v > knee {
                            let new = min(knee + most * logf(1 + bend * (v - knee)), 1)
                            c *= new / v
                            // The middle of a lamp is white, its edge has the colour.
                            c += (SIMD3(repeating: new) - c) * (0.75 * smooth(0.9, 1, new))
                        }
                        c.clamp(lowerBound: .zero, upperBound: .one)
                        let i = SIMD3(c.x.squareRoot(), c.y.squareRoot(), c.z.squareRoot()) * 2047.99
                        func value(_ p: Float) -> UInt16 { let n = Int(p), f = p - Float(n); return UInt16(min(max(s[n] + (s[n + 1] - s[n]) * f, 0), 1) * 65535) }
                        line[x] = SIMD4(value(i.x), value(i.y), value(i.z), .max)
                    }
                }
            }
        }
        }
        return pixels
    }
}

extension NightStack.Result {
    /// A photo file with 10 bits for each colour, so the dark parts have no steps. `properties` are those of a photo of the series.
    func file(properties: [String: Any], context: CIContext) -> Data? {
        let space = CGColorSpace(name: isP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        let picture = CIImage(bitmapData: pixels, bytesPerRow: width * 8, size: CGSize(width: width, height: height), format: .RGBA16, colorSpace: space)
            .settingProperties(properties)
        let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95]
        return (try? context.heif10Representation(of: picture, colorSpace: space, options: options))
            ?? context.heifRepresentation(of: picture, format: .RGBA8, colorSpace: space, options: options)
            ?? context.jpegRepresentation(of: picture, colorSpace: space, options: options)
    }
}
