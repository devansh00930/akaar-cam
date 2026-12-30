import Foundation

/// Looks at a small copy of a photo and decides how to finish it. Plain numbers, so it can be tested anywhere.
struct PhotoPlan {
    var lift: Float = 0          // stops
    var squeeze: Float = 1       // contrast of the large areas
    var detail: Float = 1.16
    var sharpen: Float = 0.75
    var black: Float = 0
    var vibrance: Float = 0.2
    /// Large areas of the picture: base = a * stops + b. Two numbers for each point.
    var guide: [SIMD2<Float>] = []

    /// `light` is the small photo in light, after the lens fix, `before` without it. 18% grey is 0.18.
    init(light: [SIMD3<Float>], before: [SIMD3<Float>], width: Int, height: Int) {
        func inStops(_ c: SIMD3<Float>) -> Float { log2(max(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z, 0.0004)) }
        let stops = light.map(inStops)
        let sorted = stops.sorted()
        func part(_ p: Double) -> Float { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let dark = part(0.02), middle = part(0.5), bright = part(0.98)
        let range = max(bright - dark, 1)

        // iOS exposes well most of the time, so this only helps where the picture is clearly too dark or too bright.
        let wanted = log2(Float(0.16)) - middle
        lift = min(max(wanted * 0.32, -0.12), 0.55)
        if middle < -6.5 { lift *= 0.5 }                                  // night stays night
        if part(0.98) > 1.2, lift > 0 { lift *= 0.6 }                     // keep the sky
        // Taking off haze makes the picture darker. That is given back, only the contrast stays.
        let old = before.map(inStops).sorted()
        lift += min(max(old[old.count / 2] - middle, 0), 0.8)
        squeeze = min(max(5.8 / range, 0.84), 1.1)

        // The darkest part of the picture becomes nearly black, but only a grey haze is taken off.
        let floor = PhotoPlan.normal(exp2(part(0.004)))
        black = min(max(floor - 0.012, 0) * 0.65, 0.035)
        let colour = light.map { c -> Float in
            let high = max(c.x, c.y, c.z)
            return high > 0.004 ? (high - min(c.x, c.y, c.z)) / high : 0
        }.reduce(0, +) / Float(max(light.count, 1))
        vibrance = min(max(0.34 - 0.35 * colour, 0.06), 0.26)

        // Edge-keeping blur (guided filter), so bright edges get no glow.
        let grid = Grid(stops, width, height)
        let radius = max(2, width / 22)
        let mean = grid.boxed(radius)
        let square = Grid(stops.map { $0 * $0 }, width, height).boxed(radius)
        var a = grid, b = grid
        for i in stops.indices {
            let change = max(square.values[i] - mean.values[i] * mean.values[i], 0)
            a.values[i] = change / (change + 0.30)
            b.values[i] = mean.values[i] * (1 - a.values[i])
        }
        let softA = a.boxed(radius), softB = b.boxed(radius)
        guide = zip(softA.values, softB.values).map { SIMD2($0, $1) }
    }

    /// The brightness of a normal picture for this light, the same as lightToNormal in Shaders.txt
    static func normal(_ light: Float) -> Float {
        let x = pow(max(light, 0), 0.88)
        return x * (3.2179972 + 0.3488713) / (3.2179972 * (0.3488713 + x))
    }

    static func light(_ normal: Float) -> Float {
        let x = normal * 3.2179972 * 0.3488713 / (3.2179972 + 0.3488713 - normal * 3.2179972)
        return pow(max(x, 0), 1.1363636)
    }

    /// The haze in a photo, the same idea as veilSpread in Shaders.txt: half local, half the whole picture.
    static func veil(light: [SIMD3<Float>], width: Int, height: Int) -> [SIMD3<Float>] {
        let average = light.reduce(SIMD3<Float>(repeating: 0), +) / Float(max(light.count, 1))
        var channels: [[Float]] = []
        for c in 0..<3 {
            let grid = Grid(light.map { $0[c] }, width, height)
            channels.append(grid.boxed(max(1, width / 9)).boxed(max(1, width / 9)).values)
        }
        return light.indices.map { (SIMD3(channels[0][$0], channels[1][$0], channels[2][$0]) + average) * 0.5 }
    }
}

extension Grid {
    /// Average of a square around each point.
    func boxed(_ radius: Int) -> Grid {
        var across = values, down = values
        for y in 0..<height {
            var sum: Float = 0, n: Float = 0
            for x in 0..<min(radius, width) { sum += values[y * width + x]; n += 1 }
            for x in 0..<width {
                if x + radius < width { sum += values[y * width + x + radius]; n += 1 }
                if x - radius - 1 >= 0 { sum -= values[y * width + x - radius - 1]; n -= 1 }
                across[y * width + x] = sum / n
            }
        }
        for x in 0..<width {
            var sum: Float = 0, n: Float = 0
            for y in 0..<min(radius, height) { sum += across[y * width + x]; n += 1 }
            for y in 0..<height {
                if y + radius < height { sum += across[(y + radius) * width + x]; n += 1 }
                if y - radius - 1 >= 0 { sum -= across[(y - radius - 1) * width + x]; n -= 1 }
                down[y * width + x] = sum / n
            }
        }
        return Grid(down, width, height)
    }
}
