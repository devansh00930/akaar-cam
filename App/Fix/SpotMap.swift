import Foundation

/// One dark spot in a lens, in the unrotated 4:3 sensor picture: 0...1 from the top left corner.
struct LensSpot: Codable, Equatable {
    var x: Float
    var y: Float
    var size: Float      // diameter as a part of the picture width
    var depth: Float     // how much darker the middle is, 0.05 = 5%
    var left: Float      // what is left of it after the fix
}

/// How much each part of the sensor picture has to be brightened. 1 = not at all.
struct SpotMap: Codable {
    var width: Int
    var height: Int
    var gains: [Float]           // red, green, blue for each point, row by row
    var fieldOfView: Float       // degrees across the picture the map was made with
    var spots: [LensSpot]
    var date: Date

    var changesPicture: Bool { !spots.isEmpty }
}

enum CalibrationError: LocalizedError, Equatable {
    case tooDark
    case tooBright
    case notPlain

    var errorDescription: String? {
        switch self {
        case .tooDark: return "The picture is too dark. Use a brighter wall or the sky."
        case .tooBright: return "The picture is too bright. Point away from the sun or lamp."
        case .notPlain: return "The picture is not plain enough. Fill the whole frame with a white wall or clear sky."
        }
    }
}

/// Finds soft dark spots in averaged pictures of a plain surface.
enum SpotFinder {
    static let width = 256
    static let height = 192

    /// `first` and `second` are averages of two halves of the frames, in linear light. A real spot is in both.
    /// `hints` are places where a spot is expected, so a fainter one counts there.
    static func analyse(first: [SIMD3<Float>], second: [SIMD3<Float>], clipped: Float, fieldOfView: Float,
                        hints: [SIMD2<Float>] = [], width: Int = width, height: Int = height) throws -> SpotMap {
        let count = width * height
        precondition(first.count == count && second.count == count)
        let mean = zip(first, second).map { ($0 + $1) * 0.5 }
        let levels = mean.map { light($0) }.sorted()
        if clipped > 0.02 { throw CalibrationError.tooBright }
        guard levels[count / 2] > 0.015 else { throw CalibrationError.tooDark }

        let all = Grid(mean.map { log(max(light($0), 1e-4)) }, width, height)
        let flat = background(of: all)
        let rest = all.minus(flat)
        let restA = Grid(first.map { log(max(light($0), 1e-4)) }, width, height).minus(flat)
        let restB = Grid(second.map { log(max(light($0), 1e-4)) }, width, height).minus(flat)
        let soft = rest.blurred(1.5)
        let softA = restA.blurred(1.5), softB = restB.blurred(1.5)
        let noise = softA.minus(softB).spread * 0.5
        let texture = soft.spread
        if texture > 0.014 { throw CalibrationError.notPlain }

        let limit = max(0.004, 4 * max(noise, texture))
        let hintReach = 0.035 * Float(width)
        func limitAt(_ x: Int, _ y: Int) -> Float {
            for hint in hints {
                let dx = Float(x) - hint.x * Float(width), dy = Float(y) - hint.y * Float(height)
                if dx * dx + dy * dy < hintReach * hintReach { return limit * 0.55 }
            }
            return limit
        }

        // From the darkest point down, so that the edge of a strong spot is not counted twice.
        var taken = [Bool](repeating: false, count: count)
        var regions: [(cells: [Int], spot: LensSpot)] = []
        let order = (0..<count).filter { soft.values[$0] < -limitAt($0 % width, $0 / width) }
            .sorted { soft.values[$0] < soft.values[$1] }
        for peak in order where !taken[peak] {
            let depth = -soft.values[peak]
            let cells = grow(from: peak, in: soft, below: -depth * 0.3)
            let isNew = !cells.contains { taken[$0] }
            for cell in cells { taken[cell] = true }
            guard isNew, regions.count < 16, let spot = check(cells, peak: peak, depth: depth, width: width, height: height),
                  -softA.values[peak] > depth * 0.55, -softB.values[peak] > depth * 0.55 else { continue }
            regions.append((cells, spot))
        }

        // Brightness follows the measured shape closely. Colour is measured with more smoothing, it is fainter.
        var gains = [Float](repeating: 1, count: count * 3)
        if !regions.isEmpty {
            let weight = window(regions.map(\.cells), sizes: regions.map(\.spot.size), width: width, height: height)
            let shape = rest.blurred(0.7)
            let wide = rest.blurred(2.5)
            for channel in 0..<3 {
                let one = Grid(mean.map { log(max($0[channel], 1e-4)) }, width, height)
                let tint = one.minus(background(of: one)).blurred(2.5).minus(wide)
                for i in 0..<count {
                    gains[i * 3 + channel] = min(max(exp(-(shape.values[i] + tint.values[i]) * weight[i]), 0.9), 2.5)
                }
            }
            // What the second half of the frames shows after the fix.
            let fixed = Grid((0..<count).map { cell in
                restB.values[cell] + log(light(SIMD3(gains[cell * 3], gains[cell * 3 + 1], gains[cell * 3 + 2])))
            }, width, height).blurred(1.5)
            for index in regions.indices {
                var left: Float = 0
                for cell in regions[index].cells { left = max(left, abs(fixed.values[cell])) }
                regions[index].spot.left = left
            }
        }
        return SpotMap(width: width, height: height, gains: gains, fieldOfView: fieldOfView,
                       spots: regions.map(\.spot), date: Date())
    }

    private static func light(_ c: SIMD3<Float>) -> Float { (c * SIMD3(0.2627, 0.6780, 0.0593)).sum() }

    /// Real spots are round and small. Shadows, wall marks and dark corners are not.
    private static func check(_ cells: [Int], peak: Int, depth: Float, width: Int, height: Int) -> LensSpot? {
        var minX = width, maxX = 0, minY = height, maxY = 0
        for cell in cells {
            minX = min(minX, cell % width); maxX = max(maxX, cell % width)
            minY = min(minY, cell / width); maxY = max(maxY, cell / width)
        }
        let w = Float(maxX - minX + 1), h = Float(maxY - minY + 1), area = Float(cells.count)
        let diameter = 2 * (area / .pi).squareRoot() / Float(width)
        guard diameter > 0.008, diameter < 0.11, max(w, h) / min(w, h) < 1.9, area / (w * h) > 0.5,
              minX > 0, minY > 0, maxX < width - 1, maxY < height - 1 else { return nil }
        return LensSpot(x: (Float(peak % width) + 0.5) / Float(width), y: (Float(peak / width) + 0.5) / Float(height),
                        size: diameter, depth: 1 - exp(-depth), left: 0)
    }

    private static func grow(from start: Int, in grid: Grid, below limit: Float) -> [Int] {
        var found = [start], seen: Set<Int> = [start], next = 0
        while next < found.count, found.count < 6000 {
            let cell = found[next], x = cell % grid.width, y = cell / grid.width
            next += 1
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
            where nx >= 0 && ny >= 0 && nx < grid.width && ny < grid.height {
                let n = ny * grid.width + nx
                if grid.values[n] < limit, seen.insert(n).inserted { found.append(n) }
            }
        }
        return found
    }

    /// 1 on the spots, fading out around them, 0 everywhere else.
    private static func window(_ regions: [[Int]], sizes: [Float], width: Int, height: Int) -> [Float] {
        var result = [Float](repeating: 0, count: width * height)
        for (cells, size) in zip(regions, sizes) {
            let radius = size * Float(width) / 2, inner = max(2, radius * 0.7), outer = inner + max(3, radius * 0.9)
            let reach = Int(outer.rounded(.up))
            var near: [Int: Float] = [:]
            for cell in cells {
                let cx = cell % width, cy = cell / width
                for y in max(0, cy - reach)...min(height - 1, cy + reach) {
                    for x in max(0, cx - reach)...min(width - 1, cx + reach) {
                        let d = Float((x - cx) * (x - cx) + (y - cy) * (y - cy))
                        let i = y * width + x
                        near[i] = min(near[i] ?? .infinity, d)
                    }
                }
            }
            for (i, d) in near {
                let t = min(max((outer - d.squareRoot()) / (outer - inner), 0), 1)
                result[i] = max(result[i], t * t * (3 - 2 * t))
            }
        }
        return result
    }

    /// Light falloff of the lens and uneven light on the wall, without the spots.
    static func background(of grid: Grid) -> Grid {
        let smooth = grid.polynomial()
        let rest = grid.minus(smooth)
        return smooth.plus(rest.median(radius: grid.width * 9 / 100, step: 3).blurred(5))
    }
}

/// A small picture of numbers.
struct Grid {
    var values: [Float]
    let width: Int
    let height: Int

    init(_ values: [Float], _ width: Int, _ height: Int) {
        self.values = values
        self.width = width
        self.height = height
    }

    func minus(_ other: Grid) -> Grid { Grid(zip(values, other.values).map { $0 - $1 }, width, height) }
    func plus(_ other: Grid) -> Grid { Grid(zip(values, other.values).map { $0 + $1 }, width, height) }

    /// Usual size of the differences, not disturbed by a few large ones.
    var spread: Float {
        let sorted = values.sorted()
        let middle = sorted[sorted.count / 2]
        return values.map { abs($0 - middle) }.sorted()[values.count / 2] * 1.4826
    }

    func blurred(_ sigma: Float) -> Grid {
        let reach = max(1, Int((sigma * 3).rounded(.up)))
        var kernel = (-reach...reach).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        var across = values, down = values
        for y in 0..<height {
            for x in 0..<width {
                var total: Float = 0
                for k in -reach...reach { total += values[y * width + min(max(x + k, 0), width - 1)] * kernel[k + reach] }
                across[y * width + x] = total
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                var total: Float = 0
                for k in -reach...reach { total += across[min(max(y + k, 0), height - 1) * width + x] * kernel[k + reach] }
                down[y * width + x] = total
            }
        }
        return Grid(down, width, height)
    }

    func median(radius: Int, step: Int) -> Grid {
        var result = values
        var window: [Float] = []
        // Every second point is enough, the result is blurred afterwards.
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                window.removeAll(keepingCapacity: true)
                for ny in stride(from: max(0, y - radius), through: min(height - 1, y + radius), by: step) {
                    for nx in stride(from: max(0, x - radius), through: min(width - 1, x + radius), by: step) {
                        window.append(values[ny * width + nx])
                    }
                }
                window.sort()
                let middle = window[window.count / 2]
                for j in 0..<2 where y + j < height {
                    for i in 0..<2 where x + i < width { result[(y + j) * width + x + i] = middle }
                }
            }
        }
        return Grid(result, width, height)
    }

    /// A smooth surface of the 4th degree through the picture. Points that lie far off are left out.
    func polynomial() -> Grid {
        let powers = (0...4).flatMap { a in (0...(4 - a)).map { (a, $0) } }
        let n = powers.count
        func terms(_ x: Int, _ y: Int) -> [Double] {
            let u = Double(x) / Double(width - 1) * 2 - 1, v = Double(y) / Double(height - 1) * 2 - 1
            let us = [1, u, u * u, u * u * u, u * u * u * u], vs = [1, v, v * v, v * v * v, v * v * v * v]
            return powers.map { us[$0.0] * vs[$0.1] }
        }
        var points: [(terms: [Double], value: Double)] = []
        for y in stride(from: 1, to: height, by: 4) {
            for x in stride(from: 1, to: width, by: 4) { points.append((terms(x, y), Double(values[y * width + x]))) }
        }
        var factors = [Double](repeating: 0, count: n)
        var limit = Double.infinity
        for _ in 0..<4 {
            var matrix = [[Double]](repeating: [Double](repeating: 0, count: n + 1), count: n)
            for point in points {
                let off = abs(point.value - zip(point.terms, factors).reduce(0) { $0 + $1.0 * $1.1 })
                if off > limit { continue }
                for i in 0..<n {
                    for j in 0..<n { matrix[i][j] += point.terms[i] * point.terms[j] }
                    matrix[i][n] += point.terms[i] * point.value
                }
            }
            for i in 0..<n { matrix[i][i] += 1e-9 }
            for i in 0..<n {
                let best = (i..<n).max { abs(matrix[$0][i]) < abs(matrix[$1][i]) } ?? i
                matrix.swapAt(i, best)
                let lead = matrix[i][i]
                guard abs(lead) > 1e-12 else { continue }
                for j in i...n { matrix[i][j] /= lead }
                for k in 0..<n where k != i {
                    let factor = matrix[k][i]
                    if factor == 0 { continue }
                    for j in i...n { matrix[k][j] -= factor * matrix[i][j] }
                }
            }
            factors = matrix.map { $0[n] }
            let offs = points.map { point in abs(point.value - zip(point.terms, factors).reduce(0) { $0 + $1.0 * $1.1 }) }.sorted()
            limit = max(offs[offs.count / 2] * 4, 0.002)
        }
        var result = values
        for y in 0..<height {
            for x in 0..<width { result[y * width + x] = Float(zip(terms(x, y), factors).reduce(0) { $0 + $1.0 * $1.1 }) }
        }
        return Grid(result, width, height)
    }
}
