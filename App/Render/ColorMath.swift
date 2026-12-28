import Foundation

/// Small 3x3 matrix, stored as rows.
struct Matrix3 {
    var r0: SIMD3<Double>
    var r1: SIMD3<Double>
    var r2: SIMD3<Double>

    init(_ v: [Double]) {
        r0 = SIMD3(v[0], v[1], v[2])
        r1 = SIMD3(v[3], v[4], v[5])
        r2 = SIMD3(v[6], v[7], v[8])
    }

    static func diagonal(_ d: SIMD3<Double>) -> Matrix3 {
        Matrix3([d.x, 0, 0, 0, d.y, 0, 0, 0, d.z])
    }

    var values: [Double] { [r0.x, r0.y, r0.z, r1.x, r1.y, r1.z, r2.x, r2.y, r2.z] }

    static func * (m: Matrix3, v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3((m.r0 * v).sum(), (m.r1 * v).sum(), (m.r2 * v).sum())
    }

    static func * (a: Matrix3, b: Matrix3) -> Matrix3 {
        func row(_ r: SIMD3<Double>) -> [Double] {
            let v = b.r0 * r.x + b.r1 * r.y + b.r2 * r.z
            return [v.x, v.y, v.z]
        }
        return Matrix3(row(a.r0) + row(a.r1) + row(a.r2))
    }

    var inverse: Matrix3? {
        let (a, b, c, d, e, f, g, h, i) = (r0.x, r0.y, r0.z, r1.x, r1.y, r1.z, r2.x, r2.y, r2.z)
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard abs(det) > 1e-12 else { return nil }
        let cofactors: [Double] = [e * i - f * h, c * h - b * i, b * f - c * e,
                                   f * g - d * i, a * i - c * g, c * d - a * f,
                                   d * h - e * g, b * g - a * h, a * e - b * d]
        return Matrix3(cofactors.map { $0 / det })
    }
}

/// Colour data that comes with every RAW frame (DNG names).
struct RawColor {
    var neutral = SIMD3<Double>(1, 1, 1)          // AsShotNeutral
    var matrix1: Matrix3?                          // XYZ -> camera, first light
    var matrix2: Matrix3?                          // XYZ -> camera, second light
    var kelvin1 = 2856.0
    var kelvin2 = 6504.0

    static let d65 = SIMD3<Double>(0.95047, 1.0, 1.08883)
    static let xyzTo2020 = Matrix3([1.7166512, -0.3556708, -0.2533663,
                                    -0.6666844, 1.6164812, 0.0157685,
                                    0.0176399, -0.0427706, 0.9421031])
    private static let bradford = Matrix3([0.8951, 0.2664, -0.1614,
                                           -0.7502, 1.7135, 0.0367,
                                           0.0389, -0.0685, 1.0296])

    /// Colour temperature of the standard lights used in DNG files.
    static func kelvin(illuminant: Int) -> Double {
        switch illuminant {
        case 17: return 2856
        case 18: return 4874
        case 19: return 6774
        case 20: return 5503
        case 22: return 7504
        case 23: return 5003
        default: return 6504
        }
    }

    /// Matrix from white-balanced camera RGB to linear BT.2020. White stays (1, 1, 1).
    func toRec2020() -> Matrix3? {
        guard let first = matrix1 ?? matrix2, let second = matrix2 ?? matrix1,
              neutral.min() > 0 else { return nil }
        var kelvin = 5000.0
        var result: Matrix3?
        // The right mix of the two matrices depends on the light, and the light on the mix.
        for _ in 0..<8 {
            let mix = share(at: kelvin)
            let blended = Matrix3(zip(first.values, second.values).map { $0 * mix + $1 * (1 - mix) })
            guard let toXYZ = blended.inverse else { return nil }
            var white = toXYZ * neutral
            guard white.y > 0, white.sum() > 0 else { return nil }
            kelvin = RawColor.kelvin(x: white.x / white.sum(), y: white.y / white.sum())
            let scale = 1 / white.y
            white *= scale
            guard let back = RawColor.bradford.inverse else { return nil }
            let from = RawColor.bradford * white, to = RawColor.bradford * RawColor.d65
            let adapt = back * Matrix3.diagonal(to / from) * RawColor.bradford
            result = RawColor.xyzTo2020 * adapt * toXYZ * Matrix3.diagonal(neutral * scale)
        }
        return result
    }

    private func share(at kelvin: Double) -> Double {
        guard abs(kelvin1 - kelvin2) > 1 else { return 0.5 }
        let t = (1 / kelvin - 1 / kelvin2) / (1 / kelvin1 - 1 / kelvin2)
        return min(max(t, 0), 1)
    }

    /// McCamy's formula
    private static func kelvin(x: Double, y: Double) -> Double {
        let n = (x - 0.3320) / (0.1858 - y)
        return min(max(449 * n * n * n + 3525 * n * n + 6823.3 * n + 5520.33, 1800), 15000)
    }
}
