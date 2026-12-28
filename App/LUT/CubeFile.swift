import Foundation

enum CubeError: LocalizedError {
    case notA3DLUT
    case badSize
    case incomplete

    var errorDescription: String? {
        switch self {
        case .notA3DLUT: return "This is not a 3D .cube LUT."
        case .badSize: return "This LUT size is not supported."
        case .incomplete: return "This .cube file is incomplete."
        }
    }
}

/// A parsed .cube file. `rgb` holds size*size*size*3 values, red changing fastest.
struct CubeFile {
    let size: Int
    let rgb: [Float]

    init(text: String) throws {
        var size = 0
        var values: [Float] = []
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, first != "#" else { continue }
            if first.isLetter {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count > 1, parts[0].uppercased() == "LUT_3D_SIZE" {
                    size = Int(parts[1]) ?? 0
                    guard (2...65).contains(size) else { throw CubeError.badSize }
                    values.reserveCapacity(size * size * size * 3)
                }
                continue
            }
            let numbers = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Float($0) }
            if numbers.count == 3 { values.append(contentsOf: numbers) }
        }
        guard size > 0 else { throw CubeError.notA3DLUT }
        guard values.count == size * size * size * 3 else { throw CubeError.incomplete }
        self.size = size
        self.rgb = values
    }
}
