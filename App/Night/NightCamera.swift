import AVFoundation
import CoreMotion
import ImageIO

/// Takes the photos of a night series, one group after another. `done` comes once, on the main queue.
final class NightCamera: NSObject, AVCapturePhotoCaptureDelegate {
    struct Series {
        let frames: [NightFrame]
        let properties: [String: Any]       // of the first long photo
    }

    private let output: AVCapturePhotoOutput
    private let queue: DispatchQueue                // the queue of the session
    private let plan: NightPlan
    private let size: CMVideoDimensions
    private let done: (Series?) -> Void
    private let lock = NSLock()
    private var frames: [NightFrame] = []           // lock
    private var properties: [String: Any] = [:]     // lock
    private var left: Int                           // lock
    private var isDone = false                      // lock
    private let began = Date()

    init(output: AVCapturePhotoOutput, queue: DispatchQueue, plan: NightPlan, size: CMVideoDimensions, done: @escaping (Series?) -> Void) {
        self.output = output
        self.queue = queue
        self.plan = plan
        self.size = size
        self.done = done
        left = plan.groups
    }

    /// Call on the queue of the session.
    func start() {
        // iOS answers in any case, this is only for the case that it does not.
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { self.finish("no answer") }
        takeGroup(isFirst: true)
    }

    private func takeGroup(isFirst: Bool) {
        let types = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        guard let type = types.first(where: { output.availablePhotoPixelFormatTypes.contains($0) }) else { return finish("no pixel format") }
        var problem = ""
        // iOS can be strict about what goes together with a series, so there is a second way.
        for way in 0..<2 {
            do {
                try guarded {
                    let long = AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                        exposureDuration: CMTime(seconds: plan.seconds, preferredTimescale: 1_000_000), iso: plan.iso)
                    let short = AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                        exposureDuration: CMTime(seconds: plan.shortSeconds, preferredTimescale: 1_000_000), iso: plan.shortISO)
                    let settings = AVCapturePhotoBracketSettings(
                        rawPixelFormatType: 0, processedFormat: [kCVPixelBufferPixelFormatTypeKey as String: type],
                        bracketedSettings: [AVCaptureBracketedStillImageSettings](repeating: long, count: plan.count) + [short])
                    settings.maxPhotoDimensions = size
                    if way == 1 { settings.photoQualityPrioritization = .speed }
                    if output.isLensStabilizationDuringBracketedCaptureSupported { settings.isLensStabilizationEnabled = true }
                    // One click is enough.
                    if #available(iOS 18.0, *), !isFirst, output.isShutterSoundSuppressionSupported { settings.isShutterSoundSuppressionEnabled = true }
                    output.capturePhoto(with: settings, delegate: self)
                }
                return
            } catch { problem = error.localizedDescription }
        }
        finish("refused: \(problem)")
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let buffer = photo.pixelBuffer else {
            Diagnostics.shared.note("night photo: \(error?.localizedDescription ?? "no picture")")
            return
        }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let own = photo.bracketSettings as? AVCaptureManualExposureBracketedStillImageSettings
        let seconds = own?.exposureDuration.seconds ?? (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? 0
        let iso = own?.iso ?? (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 0
        // Copied at once, because the camera needs its memory again.
        guard let frame = NightFrame(buffer, light: Float(seconds) * iso) else { return }
        lock.lock()
        if !isDone {
            frames.append(frame)
            if properties.isEmpty, frame.light > plan.light * 0.6 { properties = photo.metadata }
        }
        lock.unlock()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { Diagnostics.shared.note("night group: \(error.localizedDescription)") }
        lock.lock()
        left -= 1
        let more = left > 0 && !isDone
        lock.unlock()
        if more, error == nil { queue.async { self.takeGroup(isFirst: false) } } else { finish(nil) }
    }

    private func finish(_ problem: String?) {
        lock.lock()
        let first = !isDone
        isDone = true
        let frames = self.frames, properties = self.properties
        self.frames = []
        lock.unlock()
        guard first else { return }
        let long = frames.filter { $0.light > plan.light * 0.6 }.count
        Diagnostics.shared.note(String(format: "night series %.1f s: %@, %d photos, %d long%@", Date().timeIntervalSince(began), plan.note, frames.count, long,
                                       problem.map { ", " + $0 } ?? ""))
        DispatchQueue.main.async { self.done(long >= 2 ? Series(frames: frames, properties: properties) : nil) }
    }
}

/// Feels if the phone is held in a hand or stands still. Main queue.
final class RestMeter {
    private let motion = CMMotionManager()
    private var last: [Double] = []

    func start() {
        guard motion.isGyroAvailable, !motion.isGyroActive else { return }
        last = []
        motion.gyroUpdateInterval = 0.1
        motion.startGyroUpdates(to: .main) { [weak self] data, _ in
            guard let self, let r = data?.rotationRate else { return }
            last.append((r.x * r.x + r.y * r.y + r.z * r.z).squareRoot())
            if last.count > 12 { last.removeFirst() }
        }
    }

    func stop() {
        motion.stopGyroUpdates()
        last = []
    }

    /// A hand is never this calm. The gyro has a small constant error, so only the change counts.
    var isResting: Bool {
        guard last.count >= 10 else { return false }
        return last.max()! < 0.05 && last.max()! - last.min()! < 0.012
    }
}
