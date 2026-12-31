import AVFoundation
import Foundation
import PhotosUI
import SwiftUI

/// Where the calibration is right now.
enum CalibrationStep: Equatable {
    case off
    case aim                    // the user points at a wall
    case measuring(Double)      // 0...1
    case working
    case found(SpotMap)
    case failed(String)

    static func == (a: CalibrationStep, b: CalibrationStep) -> Bool {
        switch (a, b) {
        case (.off, .off), (.aim, .aim), (.working, .working): return true
        case (.measuring(let x), .measuring(let y)): return x == y
        case (.failed(let x), .failed(let y)): return x == y
        case (.found(let x), .found(let y)): return x.date == y.date
        default: return false
        }
    }
}

extension Lens {
    /// 1x and 2x are the same camera, so they share a spot map.
    var camera: Lens { self == .wide2x ? .wide : self }

    static let calibrated: [Lens] = [.ultraWide, .wide, .tele]

    /// Spots seen by hand on this phone's main camera. The calibration looks closer at these places.
    var spotHints: [SIMD2<Float>] { camera == .wide ? [SIMD2(0.136, 0.162), SIMD2(0.739, 0.159)] : [] }
}

extension CameraEngine {
    // MARK: Spot Fix

    var spotMap: SpotMap? { spotMaps[lens.camera] }

    /// Spot Fix changes the picture of the lens in use.
    var fixesSpots: Bool { spotFix && spotMap?.changesPicture == true }

    /// Electronic stabilization moves the picture over the sensor and iOS does not say how far.
    /// The spots would leave their place, so it is off while they are being fixed.
    var stabilizes: Bool { stabilization && !fixesSpots }

    var dehaze: Float { dehazeValues[lens.camera.rawValue] ?? (lens.camera == .wide ? 0.25 : 0) }

    /// What the panel says about the lens in use.
    var spotText: String {
        if lens == .front { return "Not for the front camera" }
        if mode == .portrait { return "Not in Portrait" }
        guard let map = spotMap else { return "\(lens.camera.rawValue) is not calibrated yet" }
        let count = map.spots.count
        return count == 0 ? "\(lens.camera.rawValue) is clean" : "\(lens.camera.rawValue): \(count) spot\(count == 1 ? "" : "s") fixed"
    }

    /// ProRAW files stay as the camera made them.
    var usesEnhance: Bool { enhance && !(mode.isStill && usesPhotoRaw) }

    /// The photo AI, for normal photos only.
    var usesAI: Bool { aiEnhance && ai != nil && mode.isStill && !usesPhotoRaw && !usesPhotoLog }

    var enhanceText: String {
        if mode.isStill, usesPhotoRaw { return "Not for ProRAW" }
        let isFlat = mode.isStill ? usesPhotoLog : !savesLook
        return isFlat ? "Adds detail, log stays flat" : "Better light, detail and colour"
    }

    /// Tells the frames what to repair and to enhance. Call after everything that changes the lens, the zoom or the picture size.
    func updateFix() {
        var fix = LensFix()
        if let device, lens != .front {
            // Close-up photos come from the 0.5x lens. Depth moves the picture a little, so Portrait has no Spot Fix.
            if fixesSpots, !isMacro, mode != .portrait, let map = spotMap, let gain = gainTexture(for: lens.camera, map: map) {
                fix.gain = gain
                fix.uniforms.spot = 1
                let isRawCut = usesRaw && resolution != .openGate
                fix.uniforms.scale = LensFix.scale(
                    fieldOfView: CameraEngine.fieldOfView(device), mapFieldOfView: map.fieldOfView,
                    zoom: Float(device.videoZoomFactor / (CameraEngine.baseZoom(device, .wide))), aspect: mode.isStill || (usesRaw && !isRawCut) ? 0.75 : 9.0 / 16.0,
                    cut: isRawCut ? 3840.0 / 4032.0 : 1)
            }
            fix.dehaze = dehaze
        }
        if usesEnhance, !mode.isStill {
            fix.enhance(flat: !savesLook, iso: device?.iso ?? 100, isClean: noiseReduction)
        }
        if calibration != .off { fix = LensFix() }
        setFix(fix)
    }

    static func fieldOfView(_ device: AVCaptureDevice) -> Float {
        // The double camera shows what its 1x lens sees.
        if device.isVirtualDevice, let own = Lens.wide.device, let format = photoFormat(for: own) { return format.videoFieldOfView }
        let format = device.activeFormat
        let corrected = format.geometricDistortionCorrectedVideoFieldOfView
        return device.isGeometricDistortionCorrectionEnabled && corrected > 0 ? corrected : format.videoFieldOfView
    }

    /// Photos from the library, for the AI. The old photo stays as it is, a new one is saved.
    func enhanceOld(_ items: [PhotosPickerItem]) {
        Task { @MainActor in
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self), ai?.add(data) == true else {
                    message = "This photo could not be opened."
                    continue
                }
            }
        }
    }

    // MARK: Calibration

    /// The largest 4:3 picture of the lens, in HDR if there is one, so the map covers the whole sensor.
    static func calibrationFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func score(_ format: AVCaptureDevice.Format) -> Double {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            var value = Double(format.videoFieldOfView) * 100          // the whole sensor matters most
            if isTenBit(format) { value += 50 }
            value -= abs(Double(size.width) - 1920) / 200
            return value
        }
        return device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let type = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return size.width * 3 == size.height * 4 && size.width >= 1280 && size.width <= 4100
                && (isTenBit(format) || type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 29.9 }
        }.max { score($0) < score($1) }
    }

    func openCalibration() {
        guard isReady, !isRecording, !isSaving, lens != .front, calibration == .off else { return }
        lensBefore = lens
        calibration = .aim
        setLensForCalibration(lens.camera)
    }

    func setLensForCalibration(_ value: Lens) {
        guard calibration != .off else { return }
        calibration = .aim
        useLens(value)
    }

    func startMeasuring() {
        guard isReady, calibration != .off else { return }
        calibration = .measuring(0)
        allAuto()       // may still be locked from the last try
        // Focus close, so marks on the wall blur away. The spots do not depend on focus.
        setBrightness(0.7)
        withDevice { device in
            if device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: 0, completionHandler: nil)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
            guard case .measuring = self.calibration else { return }
            self.withDevice { device in
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.measure() }
        }
    }

    private func measure() {
        guard case .measuring = calibration, let device else { return }
        let angle = CameraEngine.fieldOfView(device), hints = lens.spotHints, name = lens.camera.rawValue
        measureWall { sums in
            DispatchQueue.main.async {
                guard self.calibration != .off else { return }
                self.calibration = .working
            }
            var step = CalibrationStep.failed("The camera gave no picture. Try again.")
            if let sums {
                do {
                    let map = try SpotFinder.analyse(first: sums.first, second: sums.second, clipped: sums.clipped,
                                                     fieldOfView: angle, hints: hints)
                    step = .found(map)
                    let list = map.spots.map { String(format: "%.3f %.3f size %.3f depth %.1f%% left %.1f%%", $0.x, $0.y, $0.size, $0.depth * 100, $0.left * 100) }
                    Diagnostics.shared.note("calibrated \(name), view \(angle): \(map.spots.count) spots \(list.joined(separator: "; "))")
                } catch {
                    step = .failed(error.localizedDescription)
                    Diagnostics.shared.note("calibration \(name) refused: \(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async {
                guard self.calibration != .off else { return }
                self.calibration = step
            }
        }
    }

    func saveCalibration(_ map: SpotMap) {
        do {
            try SpotStore.save(map, lens.camera.rawValue)
            keepMap(map, for: lens.camera)
            setSpotFix(true)
        } catch {
            message = "The calibration could not be saved."
        }
        allAuto()
        calibration = .aim
    }

    func closeCalibration() {
        guard calibration != .off else { return }
        cancelMeasuring()
        calibration = .off
        useLens(lensBefore)
    }

    #if targetEnvironment(simulator)
    func fakeCalibration() {
        let spots = [LensSpot(x: 0.136, y: 0.162, size: 0.03, depth: 0.06, left: 0.003),
                     LensSpot(x: 0.739, y: 0.159, size: 0.03, depth: 0.05, left: 0.002)]
        calibration = .found(SpotMap(width: 1, height: 1, gains: [1, 1, 1], fieldOfView: 70, spots: spots, date: Date()))
    }
    #endif
}
