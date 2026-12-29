// Checks that a RAW photo becomes the same log as the video: known light in, known log values out.
import CoreImage
import CoreVideo
import Foundation
import ImageIO

enum FrameProcessor { static func usesBT601(_ buffer: CVPixelBuffer) -> Bool { false } }

let dng = try Data(contentsOf: URL(fileURLWithPath: "build/test/patches.dng"))
guard let result = LogPhoto.make(from: dng), let source = CGImageSourceCreateWithData(result as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { print("error: no log photo"); exit(1) }
print("size", image.width, image.height, "| bits", image.bitsPerComponent, "| depth", info["Depth"] ?? "-", "| HasAlpha", info["HasAlpha"] ?? "-",
      "| orientation", info["Orientation"] ?? "-", "| maker notes", info["{MakerApple}"] ?? "none", "| bytes", result.count)
// The file is 512 x 384 and turned by 90 degrees.
var pixels = [Float](repeating: 0, count: 384 * 512 * 4)
let context = CIContext(options: [.workingColorSpace: NSNull()])
context.render(CIImage(cgImage: image, options: [.colorSpace: NSNull()]), toBitmap: &pixels, rowBytes: 384 * 16,
               bounds: CGRect(x: 0, y: 0, width: 384, height: 512), format: .RGBAf, colorSpace: nil)
func code(_ r: Double) -> Double {
    if r >= 0.01 { return 0.08550479 * log2(r + 0.00964052) + 0.69336945 }
    let d = max(r + 0.05641088, 0); return 47.28711236 * d * d
}
let patches: [[Double]] = [[0.18, 0.18, 0.18], [1, 1, 1], [3.6, 3.6, 3.6], [0.02, 0.02, 0.02], [0.5, 0.1, 0.05], [0.05, 0.3, 0.1], [0.04, 0.08, 0.5], [0.6, 0.6, 0.6]]
var worst = 0.0
for (index, c) in patches.enumerated() {
    let sx = Double(index % 4 * 128 + 64), sy = Double(index / 4 * 192 + 96)
    // Upright picture: 90 degrees clockwise
    let x = Int(383 - sy), y = Int(sx)
    let at = (y * 384 + x) * 4
    let got = (0..<3).map { Double(pixels[at + $0]) }
    let wide = [0.627404 * c[0] + 0.329283 * c[1] + 0.043313 * c[2], 0.069097 * c[0] + 0.919540 * c[1] + 0.011362 * c[2],
                0.016391 * c[0] + 0.088013 * c[1] + 0.895595 * c[2]].map(code)
    let off = zip(got, wide).map { abs($0 - $1) }.max()!
    worst = max(worst, off)
    print("light", c, "| log", got.map { String(format: "%.3f", $0) }, "wanted", wide.map { String(format: "%.3f", $0) })
}
print(String(format: "worst %.3f", worst), worst < 0.03 && image.width == 384 ? "LOG PHOTO OK" : "LOG PHOTO OFF")
