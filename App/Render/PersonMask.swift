import CoreVideo
import Foundation
import ImageIO
import VideoToolbox
import Vision

/// Finds people in camera frames. Call everything on the same serial queue.
final class PersonMask {
    /// 0 = background, 255 = person.
    struct Result {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        /// Quarter turns from the camera picture to the mask, see maskPoint in Shaders.txt.
        let turn: Int
        /// Part of the picture that is a person, 0...1.
        let coverage: Float
    }

    private let request = VNGeneratePersonSegmentationRequest()
    private var handler = VNSequenceRequestHandler()
    private var transfer: VTPixelTransferSession?
    private var small: CVPixelBuffer?

    init() {
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }

    func reset() { handler = VNSequenceRequestHandler() }

    /// `angle` turns the camera picture upright: 0, 90, 180 or 270 degrees clockwise.
    func find(in buffer: CVPixelBuffer, angle: Int) -> Result? {
        guard let input = shrink(buffer) else { return nil }
        let orientation: CGImagePropertyOrientation = angle == 90 ? .right : angle == 180 ? .down : angle == 270 ? .left : .up
        guard (try? handler.perform([request], on: input, orientation: orientation)) != nil,
              let mask = request.results?.first?.pixelBuffer,
              CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let width = CVPixelBufferGetWidth(mask), height = CVPixelBufferGetHeight(mask)
        let row = CVPixelBufferGetBytesPerRow(mask)
        var bytes = [UInt8](repeating: 0, count: width * height)
        bytes.withUnsafeMutableBytes { target in
            guard let start = target.baseAddress else { return }
            for y in 0..<height { memcpy(start + y * width, base + y * row, width) }
        }
        var sum = 0, count = 0
        for i in stride(from: 0, to: bytes.count, by: 37) {
            sum += Int(bytes[i])
            count += 1
        }
        // The mask comes back upright.
        return Result(bytes: bytes, width: width, height: height, turn: angle / 90,
                      coverage: Float(sum) / Float(max(count, 1)) / 255)
    }

    /// A small normal picture: faster, and it also works for 10-bit HDR frames.
    private func shrink(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA, CVPixelBufferGetWidth(buffer) <= 640 { return buffer }
        let width = 640, height = 640 * CVPixelBufferGetHeight(buffer) / max(CVPixelBufferGetWidth(buffer), 1) / 2 * 2
        if small == nil || CVPixelBufferGetHeight(small!) != height {
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
            small = nil
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &small)
        }
        guard let small, let transfer,
              VTPixelTransferSessionTransferImage(transfer, from: buffer, to: small) == noErr else { return nil }
        return small
    }
}
