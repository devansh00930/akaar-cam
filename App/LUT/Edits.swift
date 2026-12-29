import Foundation

/// One slider in the Edit panel.
enum EditTool: String, CaseIterable, Identifiable {
    case exposure = "Exposure"
    case contrast = "Contrast"
    case highlights = "Highlights"
    case shadows = "Shadows"
    case warmth = "Warmth"
    case tint = "Tint"
    case saturation = "Saturation"
    case vibrance = "Vibrance"
    case sharpness = "Sharpness"
    case blur = "Blur"
    case vignette = "Vignette"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .exposure: return "sun.max"
        case .contrast: return "circle.lefthalf.filled"
        case .highlights: return "circle.fill"
        case .shadows: return "circle"
        case .warmth: return "thermometer.medium"
        case .tint: return "drop"
        case .saturation: return "paintpalette"
        case .vibrance: return "sparkles"
        case .sharpness: return "triangle"
        case .blur: return "person.and.background.dotted"
        case .vignette: return "circle.dashed"
        }
    }

    var range: ClosedRange<Float> {
        switch self {
        case .sharpness, .blur, .vignette: return 0...1
        default: return -1...1
        }
    }
}

/// Lightroom-style changes, all 0 when nothing is changed.
struct Edits: Equatable {
    private(set) var values: [String: Float] = [:]

    init() {}

    init(saved: [String: Any]?) {
        for tool in EditTool.allCases {
            guard let number = saved?[tool.rawValue] as? NSNumber else { continue }
            self[tool] = number.floatValue
        }
    }

    subscript(tool: EditTool) -> Float {
        get { values[tool.rawValue] ?? 0 }
        set {
            let value = min(max(newValue, tool.range.lowerBound), tool.range.upperBound)
            values[tool.rawValue] = abs(value) < 0.005 ? nil : value
        }
    }

    var isEmpty: Bool { values.isEmpty }

    /// Changes that depend on the colour only, so they fit in a LUT.
    var changesColor: Bool {
        EditTool.allCases.contains { ![.sharpness, .blur, .vignette].contains($0) && self[$0] != 0 }
    }

    // MARK: Colour maths, on flat log

    /// Log curve and back, the same as sceneToLog in Shaders.txt
    private static func encode(_ r: Float) -> Float {
        if r >= 0.01 { return 0.08550479 * log2(r + 0.00964052) + 0.69336945 }
        let d = max(r + 0.05641088, 0)
        return 47.28711236 * d * d
    }

    private static func decode(_ p: Float) -> Float {
        if p >= 0.20855 { return exp2((p - 0.69336945) / 0.08550479) - 0.00964052 }
        return (max(p, 0) / 47.28711236).squareRoot() - 0.05641088
    }

    private static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Changes one log colour. Prepared once, because it runs for every point of a LUT.
    func colorChange() -> (SIMD3<Float>) -> SIMD3<Float> {
        let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let warmth = self[.warmth], tint = self[.tint]
        var gain = SIMD3<Float>(exp2(0.45 * warmth + 0.12 * tint), exp2(-0.22 * tint), exp2(-0.45 * warmth + 0.12 * tint))
        gain *= exp2(2 * self[.exposure]) / (gain * SIMD3(0.2627, 0.6780, 0.0593)).sum()
        let changesLight = gain != SIMD3(repeating: 1)
        let contrast = 1 + 0.5 * self[.contrast]
        let highlights = (self[.highlights] < 0 ? 0.11 : 0.16) * self[.highlights], shadows = 0.10 * self[.shadows]

        return { color in
            var v = color
            if changesLight {
                for i in 0..<3 {
                    let light = Edits.decode(v[i])
                    v[i] = Edits.encode(light > 0 ? light * gain[i] : light)
                }
            }
            let before = (v * weights).sum()
            var y = 0.488 + (before - 0.488) * contrast                      // 18% grey stays where it is
            y += highlights * Edits.smooth(0.50, 0.85, y)
            y += shadows * Edits.smooth(0.14, 0.32, y) * (1 - Edits.smooth(0.32, 0.54, y))
            v += SIMD3(repeating: y - before)
            return SIMD3(min(max(v.x, 0), 1), min(max(v.y, 0), 1), min(max(v.z, 0), 1))
        }
    }

    /// Saturation and vibrance, on the finished picture. Strong colours stop before they clip, so their hue stays.
    func saturationChange() -> (SIMD3<Float>) -> SIMD3<Float> {
        let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let saturation = self[.saturation] < 0 ? 1 + self[.saturation] : 1 + 0.8 * self[.saturation]
        let vibrance = 0.8 * self[.vibrance]
        if saturation == 1, vibrance == 0 { return { $0 } }
        return { v in
            let y = (v * weights).sum()
            let color = v - SIMD3(repeating: y)
            var amount = max(saturation * (1 + vibrance * (1 - Edits.smooth(0.08, 0.6, v.max() - v.min()))), 0)
            if amount > 1 {
                var room: Float = 100
                for i in 0..<3 where abs(color[i]) > 0.0001 {
                    room = min(room, (color[i] > 0 ? 1 - y : -y) / color[i])
                }
                if amount > room { amount = max(1, room + (amount - room) * 0.2) }
            }
            let result = SIMD3(repeating: y) + color * amount
            return SIMD3(min(max(result.x, 0), 1), min(max(result.y, 0), 1), min(max(result.z, 0), 1))
        }
    }

    // MARK: One LUT for everything

    static let cubeSize = 48

    /// The changes and the LUT together. `look` nil keeps flat log.
    func combined(with look: LUTTable?, strength: Float) -> LUTTable {
        let n = Edits.cubeSize
        let change = colorChange()
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(n * n * n)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n { points.append(change(SIMD3(Float(r), Float(g), Float(b)) / Float(n - 1))) }
            }
        }
        if let look {
            let graded = look.apply(to: points)
            for i in points.indices { points[i] += (graded[i] - points[i]) * strength }
        }
        let finish = saturationChange()
        var rgb: [Float] = []
        rgb.reserveCapacity(points.count * 3)
        for point in points.map(finish) {
            rgb.append(point.x)
            rgb.append(point.y)
            rgb.append(point.z)
        }
        return .float(size: n, rgb: rgb)
    }
}
