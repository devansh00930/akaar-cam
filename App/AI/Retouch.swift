import Foundation

/// The last touch on a finished photo, place by place, like an editor does it by hand.
/// Against the sun: takes off the glare where it is, opens the dark walls, makes the sky deeper and the light around the sun golden.
/// Flowers and food: brings back the texture in bright petals and leads the eye to the subject.
/// All decisions are made on a small copy. Plain arithmetic, so it also works while the app is closed.
struct Retouch {
    private enum Kind { case sun, bloom }

    private let kind: Kind
    private let width: Int, height: Int
    private let fields: [[SIMD4<Float>]]        // smooth values for each place, rows from the top
    private let gains: [Float]                  // how much a dark place opens, by its brightness
    private let amount: Float
    private(set) var note = ""

    private static let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
    static let side = 256

    @inline(__always) private static func level(_ c: SIMD3<Float>) -> Float { (c * weights).sum() }

    @inline(__always) private static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Same colour, other brightness. `colour` says how much the colours follow.
    @inline(__always) private static func relight(_ c: SIMD3<Float>, _ old: Float, _ new: Float, _ colour: Float) -> SIMD3<Float> {
        let gain = min(new / max(old, 0.003), 3)
        return SIMD3(repeating: new) + (c - SIMD3(repeating: old)) * (1 + (gain - 1) * colour)
    }

    // MARK: Small copies

    /// A small copy of finished pixels (RGBA, 8 bits).
    static func small(_ pixels: UnsafeMutableRawPointer, width: Int, height: Int) -> (values: [SIMD3<Float>], width: Int, height: Int) {
        let w = side, h = max(16, Int((Float(side) * Float(height) / Float(width)).rounded()))
        let from = pixels.assumingMemoryBound(to: SIMD4<UInt8>.self)
        var out = [SIMD3<Float>](repeating: .zero, count: w * h)
        out.withUnsafeMutableBufferPointer { out in
            let to = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let y0 = y * height / h, y1 = max((y + 1) * height / h, y0 + 1), stepY = max((y1 - y0) / 8, 1)
                for x in 0..<w {
                    let x0 = x * width / w, x1 = max((x + 1) * width / w, x0 + 1), stepX = max((x1 - x0) / 8, 1)
                    var sum = SIMD3<Float>.zero, count: Float = 0
                    for v in stride(from: y0, to: y1, by: stepY) {
                        for u in stride(from: x0, to: x1, by: stepX) {
                            let c = from[v * width + u]
                            sum += SIMD3(Float(c.x), Float(c.y), Float(c.z))
                            count += 1
                        }
                    }
                    to[y * w + x] = sum / (count * 255)
                }
            }
        }
        return (out, w, h)
    }

    private typealias Grid = PortraitBlur.Grid

    /// Values a and b with a * brightness + b = a soft version of `wanted` that keeps the edges of the photo.
    private static func edges(_ light: Grid, _ wanted: Grid, _ r: Int, _ few: Float) -> (a: Grid, b: Grid) {
        let mi = light.boxed(r), mp = wanted.boxed(r)
        let ip = light.with(wanted) { $0 * $1 }.boxed(r), ii = light.map { $0 * $0 }.boxed(r)
        var a = light, b = light
        for i in a.values.indices {
            a.values[i] = (ip.values[i] - mi.values[i] * mp.values[i]) / (ii.values[i] - mi.values[i] * mi.values[i] + few)
            b.values[i] = mp.values[i] - a.values[i] * mi.values[i]
        }
        return (a.boxed(r), b.boxed(r))
    }

    /// Three box blurs are nearly a real soft blur.
    private static func soft(_ g: Grid, _ sigma: Float) -> Grid {
        let r = max(Int((sigma * 0.98).rounded()), 1)
        return g.boxed(r).boxed(r).boxed(r)
    }

    // MARK: Against the sun

    /// nil when there is no sun in a sky.
    static func sun(_ photo: [SIMD3<Float>], width w: Int, height h: Int, amount k: Float = 1) -> Retouch? {
        guard photo.count == w * h, w > 32, h > 32 else { return nil }
        var light = Grid(w, h)
        for i in photo.indices { light.values[i] = level(photo[i]) }

        // The sun is one small, white spot.
        let hot = light.values.indices.filter { light.values[$0] > 0.96 }
        guard hot.count >= 6, hot.count < w * h / 12 else { return nil }
        var cx: Float = 0, cy: Float = 0
        for _ in 0..<4 {
            // The middle of the largest group: start with all, then only what is near.
            let isFirst = cx == 0
            var sx: Float = 0, sy: Float = 0, n: Float = 0
            for i in hot {
                let x = Float(i % w), y = Float(i / w)
                if isFirst || hypotf(x - cx, y - cy) < 0.14 * Float(w) { sx += x; sy += y; n += 1 }
            }
            guard n > 0 else { return nil }
            cx = max(sx / n, 0.01)
            cy = sy / n
        }
        let near = hot.filter { hypotf(Float($0 % w) - cx, Float($0 / w) - cy) < 0.12 * Float(w) }.count
        guard Float(near) > Float(hot.count) * 0.75 else { return nil }
        func distance(_ x: Int, _ y: Int) -> Float { hypotf(Float(x) - cx, Float(y) - cy) / Float(w) }

        let sky = findSky(light, photo, distance)
        let part = sky.mean
        guard part > 0.15, part < 0.97, sky.values[min(Int(cy), h - 1) * w + min(Int(cx), w - 1)] > 0.5 else { return nil }
        // A room with a lamp is not meant: below the sky it has to be clearly darker.
        var ground: [Float] = []
        for i in 0..<(w * h) where sky.values[i] < 0.5 { ground.append(light.values[i]) }
        ground.sort()
        guard ground[ground.count / 2] < 0.42 else { return nil }

        var horizon: Float = 0
        for x in 0..<w { horizon += Float((0..<h).last { sky.values[$0 * w + x] > 0.5 } ?? 0) / Float(w) }

        // How golden the light is already, and how blue the sky. A white midday sun does not turn into a sunset.
        var warm: Float = 0, warmCount: Float = 0, blue: Float = 0, blueCount: Float = 0
        for y in 0..<h {
            for x in 0..<w where sky.values[y * w + x] > 0.5 {
                let d = distance(x, y), c = photo[y * w + x]
                if d > 0.06, d < 0.2 { warm += c.x - c.z; warmCount += 1 }
                if d > 0.35 { blue += c.z - c.x; blueCount += 1 }
            }
        }
        let gold = min(max(warm / max(warmCount, 1) / 0.10, 0.15), 1)
        let deep = blueCount > 0 ? min(max(blue / blueCount / 0.06, 0.2), 1) : 0

        let mask = edges(light, sky, 2, 0.001)

        // The glare lies over the walls like thin fog, thicker near the sun. The darkest points around each place show how thick.
        let solid = sky.boxed(1).map { $0 < 0.01 ? 1 : 0 }
        let amountOf = soft(solid, 22)
        var fog = (0..<3).map { channel -> Grid in
            var dark = Grid(w, h, 1)
            for i in photo.indices where solid.values[i] > 0 { dark.values[i] = photo[i][channel] }
            dark = lowest(dark, 4)
            for i in dark.values.indices where dark.values[i] > 0.99 || solid.values[i] == 0 { dark.values[i] = 0 }
            return soft(dark, 22).with(amountOf) { min($0 / max($1, 0.02), 1) * 0.72 * k }
        }
        // Red bricks have little green and blue in their dark points, and then grey walls would turn green.
        // What was not greener or bluer than red before must not be it afterwards. Real grass stays green.
        func usual(_ value: (Int) -> Float) -> Grid {
            var g = Grid(w, h)
            for i in photo.indices where solid.values[i] > 0 { g.values[i] = value(i) }
            return soft(g, 12).with(soft(solid, 12)) { $0 / max($1, 0.02) }
        }
        for channel in 1..<3 {
            let before = usual { photo[$0][channel] - photo[$0].x }
            let now = usual { max(photo[$0][channel] - fog[channel].values[$0], 0) - max(photo[$0].x - fog[0].values[$0], 0) }
            fog[channel] = fog[channel].with(now.with(before) { max($0 - max($1, 0), 0) * 0.9 }) { $0 + $1 }
        }

        var work = light
        for y in 0..<h {
            for x in 0..<w where sky.values[y * w + x] < 0.5 {
                let i = y * w + x
                let c = photo[i] - SIMD3(fog[0].values[i], fog[1].values[i], fog[2].values[i])
                work.values[i] = level(c.clamped(lowerBound: .zero, upperBound: .one))
            }
        }
        let base = edges(work, work, 4, 0.004)
        let gains = (0..<256).map { i -> Float in
            let b = Float(i) / 255
            let open = min(max(powf(0.20 / max(b, 0.02), 0.62), 1), 2.9)
            let black = 0.35 * (1 - smooth(0.012, 0.05, b))        // pure black has only noise in it
            return 1 + (open * (1 - black) + black - 1) * k
        }

        var f0 = [SIMD4<Float>](repeating: .zero, count: w * h), f1 = f0, f2 = f0, f3 = f0
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x, d = distance(x, y)
                let far = smooth(0.06, 0.5, d), up = 1 - smooth(0, max(horizon, 1), Float(y)), low = smooth(horizon * 0.65, max(horizon, 1), Float(y))
                let sideX: Float = (Float(x) - Float(w) / 2) / (Float(w) * 0.62), sideY: Float = (Float(y) - Float(h) / 2) / (Float(h) * 0.72)
                let corner = hypotf(sideX, sideY)
                f0[i] = SIMD4(mask.a.values[i], mask.b.values[i], base.a.values[i], base.b.values[i])
                f1[i] = SIMD4(fog[0].values[i], fog[1].values[i], fog[2].values[i], 1 - 0.14 * k * smooth(0.55, 1, corner))
                let colder = k * deep * far * (0.4 + 0.6 * up)
                let darker: Float = 0.25 * far * (0.55 + 0.45 * up) + 0.07 * smooth(0.03, 0.12, d)
                f2[i] = SIMD4(-0.030 * colder, -0.004 * colder, 0.034 * colder, 1 - k * darker)
                let ring: Float = expf(-powf(d / 0.19, 2)), band: Float = 0.55 * low * expf(-powf(d / 0.5, 2))
                let glow: Float = 0.09 * expf(-powf(d / 0.22, 2))
                f3[i] = SIMD4(k * gold * (ring + band), k * gold * glow, 1 + 0.45 * k * far * deep, 0.9 * k * smooth(0.05, 0.12, d))
            }
        }
        var made = Retouch(kind: .sun, width: w, height: h, fields: [f0, f1, f2, f3], gains: gains, amount: k)
        made.note = String(format: "sun at %.2f %.2f, sky %.0f %%, gold %.2f, blue %.2f", cx / Float(w), cy / Float(h), part * 100, gold, deep)
        return made
    }

    private init(kind: Kind, width: Int, height: Int, fields: [[SIMD4<Float>]], gains: [Float], amount: Float) {
        self.kind = kind
        self.width = width
        self.height = height
        self.fields = fields
        self.gains = gains
        self.amount = amount
    }

    private static func lowest(_ g: Grid, _ r: Int) -> Grid {
        var side = g, out = g
        let w = g.width, h = g.height
        for y in 0..<h { for x in 0..<w { side.values[y * w + x] = (max(x - r, 0)...min(x + r, w - 1)).reduce(Float(9)) { min($0, g.values[y * w + $1]) } } }
        for y in 0..<h { for x in 0..<w { out.values[y * w + x] = (max(y - r, 0)...min(y + r, h - 1)).reduce(Float(9)) { min($0, side.values[$1 * w + x]) } } }
        return out
    }

    /// From the top edge down through everything that changes slowly.
    private static func findSky(_ light: Grid, _ photo: [SIMD3<Float>], _ distance: (Int, Int) -> Float) -> Grid {
        let w = light.width, h = light.height, l = light.values
        func grow(_ open: [Int], _ isSky: inout [Bool], _ allowed: (Int, Int) -> Bool, sideways: Bool = false) {
            var list = open
            while let i = list.popLast() {
                let x = i % w, y = i / w
                for (dx, dy) in sideways ? [(1, 0), (-1, 0)] : [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let u = x + dx, v = y + dy
                    guard u >= 0, u < w, v >= 0, v < h, !isSky[v * w + u], allowed(i, v * w + u) else { continue }
                    isSky[v * w + u] = true
                    list.append(v * w + u)
                }
            }
        }
        var found = [Bool](repeating: false, count: w * h)
        let top = (0..<w).filter { l[$0] > 0.35 }
        for i in top { found[i] = true }
        grow(top, &found, { l[$1] > 0.3 && (abs(l[$0] - l[$1]) < 0.045 || l[$1] > 0.9) })

        // Glare can hide the edge of a roof. In each column the sky ends where it gets darker and stays darker.
        for x in 0..<w {
            for y in 1..<(h - 2) where distance(x, y) > 0.085 && l[(y - 1) * w + x] - l[(y + 1) * w + x] > 0.06 {
                let below = ((y + 1)..<min(y + 7, h)).map { l[$0 * w + x] }.sorted()
                if l[(y - 1) * w + x] - below[below.count / 2] > 0.12 {
                    for v in (y + 1)..<h { found[v * w + x] = false }
                    break
                }
            }
        }
        // Only what still hangs together with the top.
        var kept = [Bool](repeating: false, count: w * h)
        let start = top.filter { found[$0] }
        for i in start { kept[i] = true }
        grow(start, &kept, { found[$1] })
        // Under a roof edge or a pole the sky goes on, so it may grow to the side again.
        grow(kept.indices.filter { kept[$0] }, &kept, { l[$1] > 0.45 && abs(l[$0] - l[$1]) < 0.03 }, sideways: true)

        // Thin wires and poles belong to the sky: first larger, then smaller again.
        var grid = Grid(w, h)
        for i in kept.indices where kept[i] { grid.values[i] = 1 }
        let larger = lowest(grid.map { -$0 }, 2).map { -$0 }
        return lowest(larger, 2)
    }

    // MARK: Flowers and food

    /// `box` is the subject, 0...1 from the top left.
    static func bloom(_ photo: [SIMD3<Float>], width w: Int, height h: Int, box: CGRect, amount k: Float = 0.8) -> Retouch? {
        guard photo.count == w * h, w > 32, h > 32 else { return nil }
        var light = Grid(w, h)
        for i in photo.indices { light.values[i] = level(photo[i]) }
        let fine = edges(light, light, 2, 0.0008), wide = edges(light, light, 6, 0.01)
        let cx = Float(box.midX) * Float(w), cy = Float(box.midY) * Float(h), rx = max(Float(box.width) * Float(w) / 2, 8), ry = max(Float(box.height) * Float(h) / 2, 8)
        var f0 = [SIMD4<Float>](repeating: .zero, count: w * h), f1 = f0
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x, dx = Float(x) - cx, dy = Float(y) - cy
                f0[i] = SIMD4(fine.a.values[i], fine.b.values[i], wide.a.values[i], wide.b.values[i])
                let away = hypotf(dx / (Float(w) * 0.57), dy / (Float(h) * 0.6)), inside = hypotf(dx / rx, dy / ry)
                f1[i] = SIMD4(1 - smooth(1, 1.5, inside), 1 - 0.27 * k * smooth(0.5, 1.15, away), 0, 0)
            }
        }
        var made = Retouch(kind: .bloom, width: w, height: h, fields: [f0, f1], gains: [], amount: k)
        made.note = String(format: "subject at %.2f %.2f", box.midX, box.midY)
        return made
    }

    // MARK: On the full photo

    /// Changes finished pixels (RGBA, 8 bits) in place.
    func apply(to pixels: UnsafeMutableRawPointer, width fullWidth: Int, height fullHeight: Int) {
        let picture = pixels.assumingMemoryBound(to: SIMD4<UInt8>.self)
        let w = width, h = height, count = fields.count
        DispatchQueue.concurrentPerform(iterations: fullHeight) { y in
            // The fields of this row, then between two columns.
            let v = min(max((Float(y) + 0.5) * Float(h) / Float(fullHeight) - 0.5, 0), Float(h - 1)), j = min(Int(v), h - 2), fy = v - Float(j)
            var row = [SIMD4<Float>](repeating: .zero, count: count * w)
            for f in 0..<count {
                fields[f].withUnsafeBufferPointer { p in
                    for x in 0..<w { row[x * count + f] = p[j * w + x] + (p[(j + 1) * w + x] - p[j * w + x]) * fy }
                }
            }
            let line = picture + y * fullWidth, scale = Float(w) / Float(fullWidth)
            var seed = UInt32(truncatingIfNeeded: y &* 7919 &+ 3) | 1
            row.withUnsafeBufferPointer { r in
                gains.withUnsafeBufferPointer { gains in
                    for x in 0..<fullWidth {
                        let u = min(max((Float(x) + 0.5) * scale - 0.5, 0), Float(w - 1)), i = min(Int(u), w - 2), fx = u - Float(i)
                        let a = r.baseAddress! + i * count, b = a + count
                        let old = line[x], c = SIMD3(Float(old.x), Float(old.y), Float(old.z)) / 255
                        let f0 = a[0] + (b[0] - a[0]) * fx, f1 = a[1] + (b[1] - a[1]) * fx
                        var out = kind == .sun ? sunny(c, f0, f1, a[2] + (b[2] - a[2]) * fx, a[3] + (b[3] - a[3]) * fx, gains) : blooming(c, f0, f1)
                        seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                        out = out * 255 + 0.5 + (Float(seed & 1023) / 1023 - 0.5) * 1.6       // no bands in the sky
                        out.clamp(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
                        line[x] = SIMD4(UInt8(out.x), UInt8(out.y), UInt8(out.z), 255)
                    }
                }
            }
        }
    }

    @inline(__always) private func sunny(_ c: SIMD3<Float>, _ f0: SIMD4<Float>, _ f1: SIMD4<Float>, _ f2: SIMD4<Float>, _ f3: SIMD4<Float>,
                                         _ gains: UnsafeBufferPointer<Float>) -> SIMD3<Float> {
        let l = Retouch.level(c), sky = Retouch.smooth(0.08, 0.92, f0.x * l + f0.y)
        let white = Retouch.smooth(0.90, 0.98, l)           // the sun itself stays as it is
        var out = SIMD3<Float>.zero
        if sky < 0.999 {
            let clear = (c - SIMD3(f1.x, f1.y, f1.z)).clamped(lowerBound: .zero, upperBound: .one)
            let old = Retouch.level(clear), base = min(max(f0.z * old + f0.w, 0), 1), gain = gains[Int(base * 255)]
            // The darkest walls do not stay black, but they get no extra contrast and no strong colours: there is only grain.
            let solid = Retouch.smooth(0.03, 0.16, base)
            let new = min(max(old * gain + (0.045 - 0.025 * solid) * amount + (old - base) * gain * 0.35 * amount * solid, 0), 1)
            var colour = Retouch.relight(clear, old, new, 0.55)
            let now = Retouch.level(colour)
            colour -= SIMD3(repeating: now)
            colour.z -= max(min(colour.z, colour.z - colour.y), 0) * 0.9       // opened shadows turn purple otherwise
            colour -= SIMD3(repeating: Retouch.level(colour))
            out = SIMD3(repeating: now) + colour * (1 + (0.55 * solid - 0.25) * amount) + SIMD3(0.010, 0.002, -0.010) * amount + SIMD3(1, 0.66, 0.3) * f3.y
            out *= 1 - sky
        }
        if sky > 0.001 {
            let base = min(max(f0.z * l + f0.w, 0), 1)
            let new = l * f2.w + (l - base) * f3.w
            var made = Retouch.relight(c, l, new, 0.7)
            let now = Retouch.level(made)
            made = SIMD3(repeating: now) + (made - SIMD3(repeating: now)) * f3.z + SIMD3(f2.x, f2.y, f2.z)
            made += SIMD3(0.070, 0.006, -0.115) * f3.x
            made += (c - made) * white
            out += made * sky
        }
        return out * (f1.w + (1 - f1.w) * white)
    }

    @inline(__always) private func blooming(_ c: SIMD3<Float>, _ f0: SIMD4<Float>, _ f1: SIMD4<Float>) -> SIMD3<Float> {
        let l = Retouch.level(c), most = c.max(), pale = (most - c.min()) / max(most, 0.01)
        let petal = f1.x * Retouch.smooth(0.45, 0.65, l) * (1 - Retouch.smooth(0.35, 0.5, pale)) * amount
        let fine = f0.x * l + f0.y, wide = f0.z * l + f0.w
        let new = min(max(l - petal * 0.085 * Retouch.smooth(0.72, 0.98, l) + petal * ((l - fine) * 1.1 + (fine - wide) * 0.35), 0), 1)
        return Retouch.relight(Retouch.relight(c, l, new, 0.5), new, new * f1.y, 0.8)
    }
}
