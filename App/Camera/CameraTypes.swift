import AVFoundation
import CoreGraphics
import Foundation

enum CameraError: LocalizedError {
    case noCamera
    case noLogFormat(String)
    case noRaw(String)
    case cannotRecord
    case nothingRecorded

    var errorDescription: String? {
        switch self {
        case .noCamera: return "This camera is not available."
        case .noLogFormat(let detail): return "10-bit video is not available for \(detail)."
        case .noRaw(let lens): return "RAW is not available on the \(lens) camera. Switched to Standard."
        case .cannotRecord: return "Recording could not start."
        case .nothingRecorded: return "Nothing was recorded."
        }
    }
}

enum CameraMode: String, CaseIterable, Identifiable {
    case timeLapse = "TIME-LAPSE"
    case slowMotion = "SLO-MO"
    case video = "VIDEO"
    case photo = "PHOTO"
    case portrait = "PORTRAIT"      // photos with a blurred background

    var id: String { rawValue }
    var isStill: Bool { self == .photo || self == .portrait }
}

/// The newest clip or photo in Photos.
struct Shot: Identifiable {
    let id: String
    let isVideo: Bool
    let image: CGImage?
}

enum PhotoSize: String, CaseIterable, Identifiable {
    case standard = "12 MP"
    case full = "48 MP"

    var id: String { rawValue }
}

let slowMotionRates = [120, 240]
let timeLapseIntervals: [Double] = [0.5, 1, 2, 5, 10]
let timerChoices = [0, 3, 10]

/// Where the log picture comes from.
enum CaptureMode: String, CaseIterable, Identifiable {
    case standard = "Standard"   // Apple's processed 10-bit HDR video, up to 60 fps
    case raw = "RAW"             // sensor data developed in the app, up to 30 fps

    var id: String { rawValue }
}

enum ExposureMode: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case shutter = "Shutter"     // fixed shutter, ISO follows the light
    case manual = "Manual"

    var id: String { rawValue }
}

enum Lens: String, CaseIterable, Identifiable {
    case ultraWide = "0.5x"
    case wide = "1x"
    case wide2x = "2x"           // middle of the 48 MP sensor
    case tele = "3x"
    case front = "Front"

    var id: String { rawValue }

    var magnification: CGFloat {
        switch self {
        case .ultraWide: return 0.5
        case .wide, .front: return 1
        case .wide2x: return 2
        case .tele: return 3
        }
    }

    var position: AVCaptureDevice.Position { self == .front ? .front : .back }

    var device: AVCaptureDevice? {
        switch self {
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide, .wide2x: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .tele: return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }
}

enum Resolution: String, CaseIterable, Identifiable {
    case openGate = "12 MP"      // the whole sensor, 4:3, RAW only
    case uhd = "4K"
    case hd = "1080p"

    var id: String { rawValue }
    var width: Int32 {
        switch self {
        case .openGate: return 4032
        case .uhd: return 3840
        case .hd: return 1920
        }
    }
    var height: Int32 {
        switch self {
        case .openGate: return 3024
        case .uhd: return 2160
        case .hd: return 1080
        }
    }
}

/// Shutter speeds as 1/x seconds. 50 and 100 avoid light flicker in India.
let shutterSpeeds: [Int] = [2, 4, 8, 15, 24, 25, 30, 48, 50, 60, 100, 120, 200, 250, 500, 1000, 2000]
let frameRates: [Int] = [24, 25, 30, 60]

struct WhiteBalancePreset: Identifiable {
    let name: String
    let kelvin: Float
    var id: String { name }
}

let whiteBalancePresets = [
    WhiteBalancePreset(name: "Bulb", kelvin: 3200),
    WhiteBalancePreset(name: "LED", kelvin: 4300),
    WhiteBalancePreset(name: "Sun", kelvin: 5600),
    WhiteBalancePreset(name: "Cloud", kelvin: 6500),
    WhiteBalancePreset(name: "Shade", kelvin: 7500)
]

/// What a night photo is doing.
enum NightStep {
    case none
    case hold       // the series is taken, the phone must not move
    case merge      // the photos are put together
}
