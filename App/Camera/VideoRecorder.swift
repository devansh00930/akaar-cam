import AVFoundation
import CoreGraphics
import Foundation
import VideoToolbox

/// How camera time becomes clip time.
enum Timing {
    case live                            // as it happens
    case even                            // RAW: uneven frames go on a fixed frame grid
    case slow                            // every frame, played at the normal rate
    case lapse(interval: Double)         // one frame every few seconds
}

struct RecordingSettings {
    var width: Int
    var height: Int
    var fps: Int
    var rotationAngle: CGFloat
    var savesLook: Bool      // false = flat log
    var timing = Timing.live
    var audioSettings: [String: Any]?

    static func bitRate(height: Int, fps: Int) -> Int {
        let base = height > 2160 ? 140_000_000 : (height == 2160 ? 100_000_000 : 45_000_000)
        return fps > 30 ? base * 3 / 2 : base
    }
}

/// Writes one 10-bit HEVC .mov file. Call everything on the same serial queue.
final class VideoRecorder {
    private let queue: DispatchQueue
    private let processor: FrameProcessor
    private let settings: RecordingSettings
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor

    private let pending = DispatchGroup()
    private var framesInFlight = 0
    private var startTime: CMTime?
    private var lastTime = CMTime.invalid
    private var stopped = false
    private var queuedSlot = -1
    private var lastSlot = -1
    private var lastOutput: CVPixelBuffer?
    private var lastPicked: CMTime?
    private(set) var droppedFrames = 0
    private(set) var writtenFrames = 0
    /// Where frames got lost, for the report.
    private(set) var lost: [String: Int] = [:]

    private func lose(_ place: String, _ count: Int = 1) {
        droppedFrames += count
        lost[place, default: 0] += count
    }

    /// The camera itself had to skip a frame.
    func cameraSkipped() {
        if startTime != nil, !stopped { lose("camera") }
    }

    var url: URL { writer.outputURL }

    var hasFailed: Bool { writer.status == .failed }

    init(url: URL, settings: RecordingSettings, processor: FrameProcessor, queue: DispatchQueue) throws {
        self.queue = queue
        self.processor = processor
        self.settings = settings

        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Keeps the clip usable if the app is closed in the middle of a take.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: RecordingSettings.bitRate(height: settings.height, fps: settings.fps),
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            AVVideoExpectedSourceFrameRateKey: settings.fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 1
        ]
        // Tagged Rec.709 so editing software shows the values as they are.
        let color: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: settings.width,
            AVVideoHeightKey: settings.height,
            AVVideoColorPropertiesKey: color,
            AVVideoCompressionPropertiesKey: compression
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        videoInput.transform = VideoRecorder.transform(angle: settings.rotationAngle,
                                                       width: CGFloat(settings.width),
                                                       height: CGFloat(settings.height))

        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: settings.width,
            kCVPixelBufferHeightKey as String: settings.height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
                                                       sourcePixelBufferAttributes: bufferAttributes)
        guard writer.canAdd(videoInput) else { throw CameraError.cannotRecord }
        writer.add(videoInput)

        if let audioSettings = settings.audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            } else {
                audioInput = nil
            }
        } else {
            audioInput = nil
        }
        guard writer.startWriting() else { throw writer.error ?? CameraError.cannotRecord }
    }

    /// Rotation is stored in the file, so pixels are never resampled.
    static func transform(angle: CGFloat, width: CGFloat, height: CGFloat) -> CGAffineTransform {
        switch (Int(angle.rounded()) % 360 + 360) % 360 {
        case 90: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        case 180: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 270: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        default: return .identity
        }
    }

    /// Changes to the LUT and edits during a take are recorded as they are seen.
    func append(_ input: FrameSource, backdrop: Backdrop?, fix: LensFix, look: LookState, at time: CMTime) {
        guard !stopped, writer.status == .writing else { return }
        if startTime == nil {
            writer.startSession(atSourceTime: time)
            startTime = time
        }
        guard let start = startTime else { return }
        var slot = 0
        var clipTime = time
        switch settings.timing {
        case .live:
            break
        case .even:
            slot = Int((CMTimeSubtract(time, start).seconds * Double(settings.fps)).rounded())
            guard slot > queuedSlot else { return }     // the phone was faster than the chosen rate
        case .slow:
            slot = queuedSlot + 1
            clipTime = gridTime(slot, from: start)
        case .lapse(let interval):
            if let lastPicked, CMTimeSubtract(time, lastPicked).seconds < interval - 0.01 { return }
            slot = queuedSlot + 1
            clipTime = gridTime(slot, from: start)
        }
        guard framesInFlight < 8, let pool = adaptor.pixelBufferPool else {
            lose("graphics")
            return
        }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created)
        guard let output = created else {
            lose("memory")
            return
        }
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        queuedSlot = slot
        lastPicked = time
        framesInFlight += 1
        pending.enter()
        processor.record(input: input, backdrop: backdrop, fix: fix, output: output, look: settings.savesLook ? look : LookState()) { [self] success in
            queue.async { [self] in
                framesInFlight -= 1
                if !success {
                    lose("graphics")
                } else if case .even = settings.timing {
                    writeEven(output, slot: slot, start: start)
                } else {
                    write(output, at: clipTime)
                }
                pending.leave()
            }
        }
    }

    private func gridTime(_ slot: Int, from start: CMTime) -> CMTime {
        CMTimeAdd(start, CMTime(value: Int64(slot), timescale: CMTimeScale(settings.fps)))
    }

    /// Fills short gaps by repeating the last picture, so the clip keeps a constant frame rate.
    private func writeEven(_ output: CVPixelBuffer, slot: Int, start: CMTime) {
        if let previous = lastOutput, lastSlot >= 0, slot > lastSlot + 1 {
            lose("raw", slot - lastSlot - 1)
            for missing in (lastSlot + 1)..<slot where slot - missing <= settings.fps {
                write(previous, at: gridTime(missing, from: start))
            }
        }
        write(output, at: gridTime(slot, from: start))
        lastSlot = slot
        lastOutput = output
    }

    private func write(_ output: CVPixelBuffer, at time: CMTime) {
        if writer.status == .writing, videoInput.isReadyForMoreMediaData,
           adaptor.append(output, withPresentationTime: time) {
            lastTime = time
            writtenFrames += 1
        } else {
            lose("encoder")
        }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard !stopped, writer.status == .writing, let start = startTime, let audioInput,
              CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), start) >= 0,
              audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sample)
    }

    func finish(completion: @escaping (Result<URL, Error>) -> Void) {
        guard !stopped else { return }
        stopped = true
        pending.notify(queue: queue) { [self] in
            guard writer.status == .writing, lastTime.isValid else {
                let error = writer.error ?? CameraError.nothingRecorded
                if writer.status == .writing { writer.cancelWriting() }
                completion(.failure(error))
                return
            }
            videoInput.markAsFinished()
            audioInput?.markAsFinished()
            writer.finishWriting { [self] in
                if writer.status == .completed {
                    completion(.success(writer.outputURL))
                } else {
                    completion(.failure(writer.error ?? CameraError.cannotRecord))
                }
            }
        }
    }
}
