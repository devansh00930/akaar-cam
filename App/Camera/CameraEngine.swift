import AVFoundation
import CoreGraphics
import Photos
import SwiftUI
import UIKit

final class CameraEngine: NSObject, ObservableObject {
    // MARK: State for the UI (main thread only)

    @Published private(set) var isReady = false
    @Published private(set) var isRecording = false
    @Published private(set) var isSaving = false
    @Published private(set) var recordSeconds = 0
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var isHot = false
    @Published private(set) var minutesLeft = 0
    @Published private(set) var permissionDenied = false
    @Published var message: String?

    @Published private(set) var lens: Lens
    @Published private(set) var resolution: Resolution
    @Published private(set) var fps: Int
    @Published private(set) var stabilization: Bool
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var noiseReduction: Bool
    @Published private(set) var zoom: CGFloat = 1        // on top of the lens, 1 = none
    @Published private(set) var isLocked = false         // focus and exposure held by a long press
    @Published private(set) var lastShot: Shot?
    @Published private(set) var spotFix: Bool
    @Published private(set) var spotMaps: [Lens: SpotMap] = [:]
    @Published private(set) var dehazeValues: [String: Float] = [:]    // one for each camera
    @Published private(set) var enhance: Bool
    @Published private(set) var aiEnhance: Bool
    @Published var calibration = CalibrationStep.off

    @Published private(set) var mode = CameraMode.video
    @Published private(set) var photoSize: PhotoSize
    @Published private(set) var photoRaw: Bool
    @Published private(set) var photoLog: Bool           // photos are saved as flat log
    @Published private(set) var fStop: Float              // f-number of Portrait
    @Published private(set) var autoMacro: Bool          // 1x photos take the 0.5x lens when something is too near
    @Published private(set) var isMacro = false          // it does so right now
    @Published private(set) var greenPlants: Bool        // the AI gives plants the green look
    @Published private(set) var mirrorSelfies: Bool      // front photos look like the live picture, as in a mirror
    @Published private(set) var logCopy: Bool            // a flat log photo is saved next to the normal one
    @Published private(set) var nightMode: Bool          // in the dark, photos are made from a series
    @Published private(set) var isDark = false
    @Published private(set) var nightStep = NightStep.none
    @Published private(set) var isCheckingRaw = false
    @Published private(set) var canShoot48 = false
    @Published private(set) var canShootRaw = false
    @Published private(set) var hasFlash = false
    @Published var flashOn = false
    @Published var timerSeconds = 0
    @Published private(set) var countdown = 0
    @Published private(set) var slowRate: Int
    @Published private(set) var lapseInterval: Double
    @Published private(set) var captureMode: CaptureMode
    @Published private(set) var rawRate = 0
    @Published private(set) var exposureMode = ExposureMode.auto
    @Published private(set) var brightness: Float = 0
    @Published private(set) var iso: Float = 100
    @Published private(set) var shutter = 50
    @Published private(set) var isoRange: ClosedRange<Float> = 50...3200
    @Published private(set) var autoWhiteBalance = true
    @Published private(set) var kelvin: Float = 5000
    @Published private(set) var autoFocus = true
    @Published private(set) var focusPosition: Float = 0.5
    @Published private(set) var canFocus = true

    @Published private(set) var selectedLook: Look?      // nil = flat log
    @Published private(set) var strength: Float = 1
    @Published private(set) var edits = Edits()
    /// Normal video and photos: no log, no LUT, no edits, no RAW. Nothing of that is lost.
    @Published private(set) var simple: Bool
    @Published var saveLUTInVideo: Bool {
        didSet {
            UserDefaults.standard.set(saveLUTInVideo, forKey: "saveLUTInVideo")
            updateFix()
        }
    }

    @Published var lockWhenRecording: Bool {
        didSet { UserDefaults.standard.set(lockWhenRecording, forKey: "lockWhenRecording") }
    }
    @Published var showGrid = false
    @Published var showReelsGuide: Bool {
        didSet { UserDefaults.standard.set(showReelsGuide, forKey: "showReelsGuide") }
    }
    @Published var showZebra = false { didSet { updateAids() } }
    @Published var showPeaking = false { didSet { updateAids() } }
    @Published var showHistogram = false { didSet { if !showHistogram { histogram = [] } } }
    @Published private(set) var histogram: [Float] = []

    let processor: FrameProcessor?
    let luts = LUTStore()

    // MARK: Capture

    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let sessionQueue = DispatchQueue(label: "akaar.session")
    private let dataQueue = DispatchQueue(label: "akaar.data", qos: .userInteractive)

    private var videoInput: AVCaptureDeviceInput?          // sessionQueue
    private var didSetUp = false                           // sessionQueue
    private(set) var device: AVCaptureDevice?              // main
    var lensBefore = Lens.wide                             // main, the lens before the calibration
    private var gainTextures: [Lens: MTLTexture] = [:]     // main
    private var photoFixer: PhotoFixer?
    /// Finishes photos in the background, see AIQueue.
    private(set) var ai: AIQueue?
    private var veilMaker: VeilMaker?                      // dataQueue
    private var wallMeter: WallMeter?                      // dataQueue
    private var guideMaker: GuideMaker?                    // dataQueue
    private let hazeMeter = HazeMeter()                    // dataQueue
    private var simpleLUT: MTLTexture?                     // main, Natural with a little more colour
    private var fixedISO: Float = 0                        // main
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var recorder: VideoRecorder?                   // dataQueue
    private var developer: RawDeveloper?                   // dataQueue
    private var rawFormat: OSType = 0                      // sessionQueue
    private var rawWanted = false                          // sessionQueue
    private var rawSize = (width: 3840, height: 2160)      // dataQueue
    private var rawEmpty = 0                               // dataQueue
    private var reducer: NoiseReducer?                     // dataQueue
    private var reduceNoise = true                         // dataQueue
    private var backLens = Lens.wide                       // main
    private var portraitLens = Lens.wide2x                 // main
    private var darkTicks = 0                              // main, see updateNight
    private var nightLight: Float = 0                      // main, ISO times seconds that the scene needs
    private var nightCamera: NightCamera?                  // main
    private let restMeter = RestMeter()                    // main
    private var tapPoint: SIMD2<Float>?                    // main, on the picture as the sensor sees it
    private var manualHold = false                         // main, see takesOwnCamera
    private var afterSetup: (() -> Void)?                  // main
    private var setupCount = 0                             // main
    private var lockCount = 0                              // main
    private var shotImage: CGImage?                        // main
    private var isBaking = false                           // main
    private var bakeAgain = false                          // main
    private let bakeQueue = DispatchQueue(label: "akaar.bake", qos: .userInitiated)
    private var backdropMaker: BackdropMaker?              // dataQueue
    private var lastGood: Setup?                           // main
    private var fullPhotoSize = CMVideoDimensions(width: 4032, height: 3024)      // main
    private var normalPhotoSize = CMVideoDimensions(width: 4032, height: 3024)    // main
    private var photoFormat: OSType = 0                    // main, 0 = ProRAW not available
    private var stills: Set<Int64> = []                    // stillLock
    private let stillLock = NSLock()
    private var countdownTimer: Timer?
    private var rawRunning = false                         // sessionQueue
    private var rawIDs: Set<Int64> = []                    // sessionQueue
    private var rawStep = 0                                // sessionQueue, see configureRaw
    private var rawGood = 0                                // sessionQueue
    private var rawLastGood = Date()                       // sessionQueue
    private var rawProbe: (start: Date, count: Int)?       // sessionQueue
    private var rawProbed = false                          // sessionQueue
    private var rawError = "no picture from the camera"    // sessionQueue
    private var rawTarget = 2                              // sessionQueue
    private var rawFailures = 0                            // sessionQueue
    private var rawCount = 0                               // dataQueue
    private var rawCountStart = Date()                     // dataQueue
    private var recordStart: Date?
    private var statusTimer: Timer?
    private var statusTicks = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    // Shared with the preview
    private let lock = NSLock()
    private var frame: FrameSource?
    private var backdrop: Backdrop?
    private var frameCount = 0
    private var speedStart = Date.distantPast              // dataQueue
    private var speedFrames = 0                            // dataQueue
    private var frameFix = LensFix()  // the fix that belongs to `frame`
    private var fix = LensFix()       // the fix for new frames, still without the haze picture
    private var lastBehind = Date.distantPast
    private var isHotForFrames = false
    private var uprightAngle = 90
    private var look = LookState()
    private var aids = PreviewAids()
    private var clipLevel: Float = 0.80
    private var rawFeed = false       // the picture comes from RAW captures
    private var rawArrived = false

    /// What the user picked, to go back to when something else does not work.
    private struct Setup: Equatable {
        var mode: CameraMode
        var lens: Lens
        var captureMode: CaptureMode
        var resolution: Resolution
        var fps: Int
    }

    override init() {
        let defaults = UserDefaults.standard
        // The app always opens on a back camera.
        let savedLens = Lens(rawValue: defaults.string(forKey: "backLens") ?? "") ?? .wide
        lens = savedLens == .front ? .wide : savedLens
        noiseReduction = defaults.object(forKey: "noiseReduction") as? Bool ?? true
        resolution = Resolution(rawValue: defaults.string(forKey: "resolution") ?? "") ?? .uhd
        let savedFPS = defaults.integer(forKey: "fps")
        fps = frameRates.contains(savedFPS) ? savedFPS : 25
        stabilization = defaults.object(forKey: "stabilization") as? Bool ?? true
        spotFix = defaults.object(forKey: "spotFix") as? Bool ?? true
        enhance = defaults.object(forKey: "enhance") as? Bool ?? true
        aiEnhance = defaults.object(forKey: "aiEnhance") as? Bool ?? true
        saveLUTInVideo = defaults.bool(forKey: "saveLUTInVideo")
        simple = defaults.bool(forKey: "simple")
        lockWhenRecording = defaults.object(forKey: "lockWhenRecording") as? Bool ?? false
        photoSize = PhotoSize(rawValue: defaults.string(forKey: "photoSize") ?? "") ?? .standard
        photoRaw = defaults.bool(forKey: "photoRaw")
        photoLog = defaults.bool(forKey: "photoLog")
        showReelsGuide = defaults.bool(forKey: "showReelsGuide")
        let savedStop = defaults.float(forKey: "stop")
        fStop = PortraitBlur.stops.contains(savedStop) ? savedStop : 2.8
        autoMacro = defaults.object(forKey: "autoMacro") as? Bool ?? true
        nightMode = defaults.object(forKey: "nightMode") as? Bool ?? true
        greenPlants = defaults.object(forKey: "greenPlants") as? Bool ?? true
        logCopy = defaults.bool(forKey: "logCopy")
        mirrorSelfies = defaults.object(forKey: "mirrorSelfies") as? Bool ?? true
        let savedSlow = defaults.integer(forKey: "slowRate")
        slowRate = slowMotionRates.contains(savedSlow) ? savedSlow : 120
        let savedInterval = defaults.double(forKey: "lapseInterval")
        lapseInterval = timeLapseIntervals.contains(savedInterval) ? savedInterval : 1
        captureMode = CaptureMode(rawValue: defaults.string(forKey: "captureMode") ?? "") ?? .standard
        var setupError: String?
        do {
            processor = try FrameProcessor()
        } catch {
            processor = nil
            setupError = error.localizedDescription
        }
        super.init()
        message = setupError ?? (Diagnostics.shared.crashedLastTime && ProcessInfo.processInfo.environment["AKAAR_SCREEN"] == nil
            ? "Akaar Cam closed by itself last time. You can send the report: Settings > Send problem report." : nil)
        backLens = lens
        if let saved = Lens(rawValue: defaults.string(forKey: "portraitLens") ?? ""), saved != .front, saved != .ultraWide { portraitLens = saved }
        reduceNoise = noiseReduction
        rawStep = min(max(defaults.integer(forKey: "rawStep"), 0), CameraEngine.lastRawStep)
        if let id = defaults.string(forKey: "look") {
            selectedLook = luts.look(id: id)
        } else {
            selectedLook = luts.defaultLook
        }
        edits = Edits(saved: defaults.dictionary(forKey: "edits"))
        updateLook()
        if let processor {
            developer = RawDeveloper(processor: processor)
            reducer = try? NoiseReducer(processor: processor)
            backdropMaker = try? BackdropMaker(processor: processor)
            veilMaker = try? VeilMaker(processor: processor)
            wallMeter = try? WallMeter(processor: processor)
            guideMaker = try? GuideMaker(processor: processor)
            photoFixer = try? PhotoFixer(processor: processor)
            // Its own fixer, because it works next to the camera.
            if let own = try? PhotoFixer(processor: processor, usesProcessor: true) { ai = AIQueue(finisher: AIFinisher(fixer: own)) }
        }
        for lens in Lens.calibrated {
            if let map = SpotStore.load(lens.rawValue) { spotMaps[lens] = map }
        }
        ai?.isHeld = { [weak self] in self?.isRecording == true || (self?.nightStep ?? .none) != .none }
        ai?.plantLook = greenPlants ? luts.green.flatMap { luts.table(for: $0) } : nil
        ai?.spotGain = { [weak self] name in
            guard let self, let lens = Lens(rawValue: name), let map = spotMaps[lens] else { return nil }
            return gainTexture(for: lens, map: map)
        }
        ai?.didSave = { [weak self] id, image in self?.lastShot = Shot(id: id, isVideo: false, image: image) }
        for (name, value) in defaults.dictionary(forKey: "dehaze") ?? [:] {
            if let number = value as? NSNumber { dehazeValues[name] = number.floatValue }
        }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneChanged), name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionInterrupted),
                           name: Notification.Name("AVCaptureSessionWasInterruptedNotification"), object: session)
        center.addObserver(self, selector: #selector(sessionFailed),
                           name: Notification.Name("AVCaptureSessionRuntimeErrorNotification"), object: session)
    }

    // MARK: Start and stop

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { video in
            AVCaptureDevice.requestAccess(for: .audio) { audio in
                DispatchQueue.main.async {
                    guard video else {
                        self.permissionDenied = true
                        return
                    }
                    self.permissionDenied = false
                    if !audio { self.message = "Microphone is off. Videos will have no sound." }
                    self.startSession(withAudio: audio)
                }
            }
        }
    }

    private func startSession(withAudio: Bool) {
        updateLenses()
        startStatusTimer()
        sessionQueue.async { [self] in
            if !didSetUp {
                didSetUp = true
                setUpOutputs(withAudio: withAudio)
            }
            if videoInput != nil {
                if !session.isRunning { try? guarded { session.startRunning() } }
                if rawWanted {
                    rawIDs = []
                    rawLastGood = Date()
                    sessionQueue.asyncAfter(deadline: .now() + 0.4) { self.startRaw() }
                }
            } else {
                DispatchQueue.main.async { self.applyFormat() }
            }
        }
    }

    func stop() {
        stopRecording()
        statusTimer?.invalidate()
        statusTimer = nil
        dataQueue.async { [self] in
            sessionQueue.async { [self] in
                rawRunning = false
                if session.isRunning { try? guarded { session.stopRunning() } }
            }
        }
    }

    private func setUpOutputs(withAudio: Bool) {
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        // Without this, iOS picks the colour space and can turn off HLG.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        videoOutput.alwaysDiscardsLateVideoFrames = false
        videoOutput.setSampleBufferDelegate(self, queue: dataQueue)
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        photoOutput.maxPhotoQualityPrioritization = .quality

        if withAudio, let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
            if #available(iOS 18.0, *), input.isMultichannelAudioModeSupported(.stereo) {
                input.multichannelAudioMode = .stereo
            }
            audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        }
        session.commitConfiguration()
    }

    // MARK: Modes

    /// RAW frames are used for normal video only.
    var usesRaw: Bool { mode == .video && captureMode == .raw && !simple && calibration == .off }

    /// What the camera runs at in the current mode.
    private var cameraRate: Int {
        switch mode {
        case .video: return fps
        case .slowMotion: return slowRate
        case .timeLapse: return 30
        case .photo, .portrait: return 30
        }
    }

    private var cameraResolution: Resolution {
        if mode == .slowMotion { return .hd }
        return resolution == .openGate && !usesRaw ? .uhd : resolution
    }

    var shownResolution: Resolution { cameraResolution }

    var availableResolutions: [Resolution] { usesRaw ? Resolution.allCases : [.uhd, .hd] }

    /// Shutter speeds that fit the current mode.
    var availableShutters: [Int] { shutterSpeeds.filter { mode.isStill || $0 >= cameraRate } }

    /// Portrait width divided by height.
    var previewAspect: CGFloat {
        mode.isStill || calibration != .off || (usesRaw && resolution == .openGate) ? 3.0 / 4.0 : 9.0 / 16.0
    }

    func setMode(_ value: CameraMode) {
        guard !isRecording, !isSaving, value != mode else { return }
        cancelCountdown()
        let wasPortrait = mode == .portrait
        mode = value
        manualHold = false
        updateLenses()
        // Portrait remembers its own lens.
        if lens != .front, value == .portrait || wasPortrait {
            let next = value == .portrait ? portraitLens : backLens
            lens = lenses.contains(next) ? next : .wide
        }
        updateLook()
        applyFormat()
    }

    /// ProRAW is a developer format, so Simple does not use it.
    var usesPhotoRaw: Bool { mode != .portrait && photoRaw && canShootRaw && !usesPhotoLog && !simple }

    var usesPhotoLog: Bool { mode == .photo && photoLog && !simple }

    func setStop(_ value: Float) {
        guard value != fStop else { return }
        fStop = value
        UserDefaults.standard.set(value, forKey: "stop")
        updateLook()
    }

    func setAutoMacro(_ value: Bool) {
        changeCamera {
            autoMacro = value
            UserDefaults.standard.set(value, forKey: "autoMacro")
        }
    }

    /// Two lenses that iOS runs as one camera. It goes to the 0.5x lens by itself when something is nearer than the 1x lens can focus.
    /// 48 MP, ProRAW, log and manual controls need the 1x camera alone.
    private var usesMacroCamera: Bool {
        autoMacro && mode == .photo && lens == .wide && !manualHold && calibration == .off
            && photoSize == .standard && !(photoRaw && !simple) && !usesPhotoLog && !usesNight
    }

    /// The dark is no problem for flash, RAW and log photos and own exposure: they stay as they are.
    var canNight: Bool {
        isDark && mode == .photo && calibration == .off && exposureMode == .auto && !usesPhotoRaw && !usesPhotoLog && !(flashOn && hasFlash)
    }

    var usesNight: Bool { nightMode && canNight }

    func setNightMode(_ value: Bool) {
        guard !isSaving else { return }
        changeCamera {
            nightMode = value
            UserDefaults.standard.set(value, forKey: "nightMode")
        }
    }

    /// For changes that may need the other camera.
    private func changeCamera(_ change: () -> Void) {
        let before = usesMacroCamera
        change()
        if usesMacroCamera != before { applyFormat() }
    }

    /// The double cameras have no manual controls. The first use of one switches to the single camera and runs `next` there.
    private func takesOwnCamera(_ next: @escaping () -> Void) -> Bool {
        guard mode.isStill, calibration == .off else { return false }
        if afterSetup != nil, !isReady {
            afterSetup = next       // still switching
            return true
        }
        guard isReady, let device, device.isVirtualDevice else { return false }
        manualHold = true
        afterSetup = next
        applyFormat()
        return true
    }

    /// Everything is automatic again, so the double camera can come back.
    private func leaveManual() {
        guard manualHold, isReady, exposureMode == .auto, autoWhiteBalance, autoFocus, calibration == .off else { return }
        manualHold = false
        applyFormat()
    }

    func setPhotoLog(_ value: Bool) {
        changeCamera { photoLog = value }
        UserDefaults.standard.set(value, forKey: "photoLog")
        updateLook()
    }

    func setSimple(_ value: Bool) {
        guard !isRecording, !isSaving, value != simple else { return }
        let before = usesRaw, macroBefore = usesMacroCamera
        simple = value
        UserDefaults.standard.set(value, forKey: "simple")
        // RAW stays off afterwards, it is the heaviest mode and is switched on by hand.
        if captureMode == .raw {
            captureMode = .standard
            UserDefaults.standard.set(CaptureMode.standard.rawValue, forKey: "captureMode")
        }
        Diagnostics.shared.note("simple \(value)")
        updateLook()
        if usesRaw != before || usesMacroCamera != macroBefore {
            updateLenses()
            applyFormat()
        }
    }

    func setPhotoSize(_ value: PhotoSize) {
        changeCamera { photoSize = value }
        UserDefaults.standard.set(value.rawValue, forKey: "photoSize")
    }

    func setPhotoRaw(_ value: Bool) {
        changeCamera { photoRaw = value }
        UserDefaults.standard.set(value, forKey: "photoRaw")
    }

    func setSlowRate(_ value: Int) {
        guard !isRecording, value != slowRate else { return }
        slowRate = value
        UserDefaults.standard.set(value, forKey: "slowRate")
        applyFormat()
    }

    func setLapseInterval(_ value: Double) {
        guard !isRecording else { return }
        lapseInterval = value
        UserDefaults.standard.set(value, forKey: "lapseInterval")
    }

    private func updateLenses() {
        lenses = Lens.allCases.filter { lens in
            guard let device = lens.device, !(mode == .portrait && lens == .ultraWide) else { return false }
            guard lens == .wide2x else { return true }
            // 2x uses zoom, which RAW does not allow.
            return !usesRaw && device.formats.contains { $0.secondaryNativeResolutionZoomFactors.contains(2) }
        }
        #if targetEnvironment(simulator)
        // No camera here: show every button, so the simulator check can see if they fit.
        lenses = usesRaw ? Lens.allCases.filter { $0 != .wide2x } : Lens.allCases.filter { mode != .portrait || $0 != .ultraWide }
        canShoot48 = mode != .portrait
        canShootRaw = mode != .portrait
        #endif
        if !lenses.contains(lens) { lens = lenses.contains(.wide) ? .wide : (lenses.first ?? .wide) }
        if mode != .portrait, !lenses.contains(backLens) { backLens = .wide }
    }

    // MARK: Lens, resolution and frame rate

    func setLens(_ value: Lens) {
        guard !isRecording, !isSaving else { return }
        guard value != lens else { return setZoomLevel(1) }      // a second tap undoes the pinch
        lens = value
        manualHold = false
        if value != .front, mode == .portrait {
            portraitLens = value
            UserDefaults.standard.set(value.rawValue, forKey: "portraitLens")
        } else if value != .front {
            backLens = value
            UserDefaults.standard.set(value.rawValue, forKey: "backLens")
        }
        applyFormat()
    }

    /// Changes the camera without remembering it, for the calibration.
    func useLens(_ value: Lens) {
        lens = lenses.contains(value) ? value : .wide
        applyFormat()
    }

    // MARK: Lens fix, see CameraEngine+LensFix.swift

    func setSpotFix(_ value: Bool) {
        guard !isRecording else { return }
        let before = stabilizes
        spotFix = value
        UserDefaults.standard.set(value, forKey: "spotFix")
        if stabilizes != before, !mode.isStill, calibration == .off { applyFormat() } else { updateFix() }
    }

    func setDehaze(_ value: Float) {
        dehazeValues[lens.camera.rawValue] = value
        UserDefaults.standard.set(dehazeValues, forKey: "dehaze")
        updateFix()
    }

    func setEnhance(_ value: Bool) {
        enhance = value
        UserDefaults.standard.set(value, forKey: "enhance")
        updateLook()
    }

    func setAIEnhance(_ value: Bool) {
        aiEnhance = value
        UserDefaults.standard.set(value, forKey: "aiEnhance")
        updateLook()
    }

    func setGreenPlants(_ value: Bool) {
        greenPlants = value
        UserDefaults.standard.set(value, forKey: "greenPlants")
        ai?.plantLook = value ? luts.green.flatMap { luts.table(for: $0) } : nil
    }

    func setMirrorSelfies(_ value: Bool) {
        mirrorSelfies = value
        UserDefaults.standard.set(value, forKey: "mirrorSelfies")
    }

    /// Call on the session queue before a photo. iOS writes both into the direction of the file, the pixels stay as the sensor saw them.
    private func turn(_ connection: AVCaptureConnection, _ angle: CGFloat, mirrored: Bool) {
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        guard connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = mirrored
    }

    func setLogCopy(_ value: Bool) {
        logCopy = value
        UserDefaults.standard.set(value, forKey: "logCopy")
    }

    func keepMap(_ map: SpotMap, for lens: Lens) {
        spotMaps[lens] = map
        gainTextures[lens] = nil
    }

    func gainTexture(for lens: Lens, map: SpotMap) -> MTLTexture? {
        if gainTextures[lens] == nil { gainTextures[lens] = processor?.gainTexture(map) }
        return gainTextures[lens]
    }

    func setFix(_ value: LensFix) {
        lock.lock()
        fix = value
        lock.unlock()
    }

    /// The phone is hot or the GPU was late in the last seconds. The preview gets simpler then, the recording does not.
    var isStrained: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHotForFrames || Date().timeIntervalSince(lastBehind) < 4
    }

    func measureWall(_ completion: @escaping (WallMeter.Sums?) -> Void) {
        dataQueue.async { [self] in
            guard let wallMeter else { return completion(nil) }
            wallMeter.begin { sums in DispatchQueue.global(qos: .userInitiated).async { completion(sums) } }
        }
    }

    func cancelMeasuring() { dataQueue.async { self.wallMeter?.cancel() } }

    private func configureCalibration(lens: Lens) throws -> AVCaptureDevice {
        guard let device = lens.device, let format = CameraEngine.calibrationFormat(for: device) else { throw CameraError.noCamera }
        let tenBit = CameraEngine.isTenBit(format)
        try editSession {
            if session.sessionPreset != .inputPriority { session.sessionPreset = .inputPriority }
            try useInput(device)
            if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
            try editDevice(device) {
                device.activeFormat = format
                device.activeColorSpace = tenBit ? .HLG_BT2020 : .sRGB
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                if format.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = true }
                setZoom(device, lens: lens)
            }
            try setPixels(tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                          lens: lens)
            if let connection = videoOutput.connection(with: .video), connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }
        }
        return device
    }

    var backLenses: [Lens] { lenses.filter { $0 != .front } }

    /// Front camera <-> the back lens used last.
    func flipCamera() {
        setLens(lens != .front ? .front : mode == .portrait ? portraitLens : backLens)
    }

    /// RAW comes straight from the sensor, so it has no zoom.
    var canZoom: Bool { isReady && !usesRaw }

    func setZoomLevel(_ value: CGFloat) {
        guard canZoom else { return }
        let level = min(max(value, 1), 5)
        withDevice { device in
            let factor = CameraEngine.baseZoom(device, lens) * level
            device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        }
        zoom = level
        updateFix()
    }

    func setNoiseReduction(_ value: Bool) {
        noiseReduction = value
        UserDefaults.standard.set(value, forKey: "noiseReduction")
        dataQueue.async { [self] in
            reduceNoise = value
            reducer?.reset()
        }
    }

    func setResolution(_ value: Resolution) {
        guard !isRecording, value != resolution else { return }
        resolution = value
        UserDefaults.standard.set(value.rawValue, forKey: "resolution")
        applyFormat()
    }

    func setFPS(_ value: Int) {
        guard !isRecording, value != fps else { return }
        fps = value
        UserDefaults.standard.set(value, forKey: "fps")
        applyFormat()
    }

    func setStabilization(_ value: Bool) {
        guard !isRecording, value != stabilization else { return }
        stabilization = value
        UserDefaults.standard.set(value, forKey: "stabilization")
        applyFormat()
    }

    func setCaptureMode(_ value: CaptureMode) {
        guard !isRecording, value != captureMode else { return }
        captureMode = value
        UserDefaults.standard.set(value.rawValue, forKey: "captureMode")
        if value == .raw, fps > 30 {
            fps = 30
            UserDefaults.standard.set(30, forKey: "fps")
        }
        updateLenses()
        applyFormat()
    }

    var availableFrameRates: [Int] { frameRates.filter { !usesRaw || $0 <= 30 } }

    private func applyFormat() {
        let mode = self.mode, raw = usesRaw
        let lens = self.lens, resolution = cameraResolution, fps = cameraRate
        let stabilization = stabilizes, isCalibrating = calibration != .off
        let depth = mode == .portrait && !manualHold, macro = usesMacroCamera
        setupCount += 1
        let count = setupCount
        isReady = false
        sessionQueue.async { [self] in
            do {
                rawRunning = false
                rawWanted = raw
                rawIDs = []
                setRawFeed(raw)
                Diagnostics.shared.note("setup \(isCalibrating ? "calibration" : mode.rawValue) \(raw ? "RAW step \(rawStep)" : "") \(lens.rawValue) \(resolution.rawValue) \(fps)")
                rawProbe = nil
                rawProbed = false
                rawTarget = 2
                let device = try guarded {
                    isCalibrating ? try configureCalibration(lens: lens)
                        : raw ? try configureRaw(lens: lens, resolution: resolution, fps: fps)
                        : mode.isStill ? try configureStill(lens: lens, isPortrait: mode == .portrait, depth: depth, macro: macro)
                        : try configure(lens: lens, resolution: resolution, fps: fps, stabilization: stabilization)
                }
                if !session.isRunning { try guarded { session.startRunning() } }
                rawLastGood = Date()
                DispatchQueue.main.async {
                    guard count == self.setupCount else { return }     // the user already picked something else
                    self.didConfigure(device, lens: lens)
                }
                if raw { sessionQueue.asyncAfter(deadline: .now() + 0.6) { self.startRaw() } }
            } catch CameraError.noRaw(let name) {
                DispatchQueue.main.async { self.leaveRaw(CameraError.noRaw(name).localizedDescription) }
            } catch {
                let text = error.localizedDescription
                Diagnostics.shared.note("setup failed: \(text)")
                DispatchQueue.main.async {
                    guard count == self.setupCount else { return }
                    self.setupFailed(text)
                }
            }
        }
    }

    /// Goes back to the last setup that worked, so the camera never stays stuck.
    private func setupFailed(_ text: String) {
        message = text
        calibration = .off
        let good = lastGood ?? Setup(mode: .video, lens: .wide, captureMode: .standard, resolution: .uhd, fps: 30)
        lastGood = nil
        guard good != currentSetup else { return }
        mode = good.mode
        lens = good.lens
        captureMode = good.captureMode
        resolution = good.resolution
        fps = good.fps
        updateLenses()
        updateLook()
        applyFormat()
    }

    private var currentSetup: Setup { Setup(mode: mode, lens: lens, captureMode: captureMode, resolution: resolution, fps: fps) }

    private func setRawFeed(_ value: Bool) {
        lock.lock()
        rawFeed = value
        rawArrived = false
        lock.unlock()
    }

    /// Changes the session in one step. The step is always closed again, also when iOS refuses something:
    /// an open one makes the next start or stop of the camera close the app.
    private func editSession(_ work: () throws -> Void) throws {
        session.beginConfiguration()
        var problem: Error?
        do { try guarded(work) } catch { problem = error }
        do {
            try guarded { session.commitConfiguration() }
        } catch {
            problem = problem ?? error
            // Back to a setup that iOS accepts, then close.
            try? guarded { if session.sessionPreset != .inputPriority { session.sessionPreset = .inputPriority } }
            try? guarded { session.commitConfiguration() }
        }
        if let problem { throw problem }
    }

    private func editDevice(_ device: AVCaptureDevice, _ work: () throws -> Void) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        try guarded(work)
    }

    /// Switches from video to the photo format of this lens.
    private func usePhotoFormat(_ device: AVCaptureDevice) throws {
        // 10-bit HDR settings left over from video do not fit a photo format, so they go first.
        try editSession {
            try useInput(device)
            if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
            videoOutput.videoSettings = [:]
            let spaces = device.activeFormat.supportedColorSpaces
            if device.activeColorSpace == .HLG_BT2020, let normal = [AVCaptureColorSpace.P3_D65, .sRGB].first(where: spaces.contains) {
                try editDevice(device) { device.activeColorSpace = normal }
            }
        }
        if session.sessionPreset == .photo { return }
        do {
            try editSession {
                guard session.canSetSessionPreset(.photo) else { throw CameraError.noCamera }
                session.sessionPreset = .photo
            }
        } catch {
            // Some lenses refuse the preset. Picking the format by hand gives the same picture.
            Diagnostics.shared.note("photo preset refused, using the format directly")
            guard let format = CameraEngine.photoFormat(for: device) else { throw CameraError.noCamera }
            try editSession {
                if session.sessionPreset != .inputPriority { session.sessionPreset = .inputPriority }
                try editDevice(device) { device.activeFormat = format }
            }
        }
    }

    /// The largest normal 4:3 format that iOS marks for photos.
    static func photoFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func score(_ format: AVCaptureDevice.Format) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let photo = format.supportedMaxPhotoDimensions.map { Int($0.width) }.max() ?? 0
            return (format.isHighestPhotoQualitySupported ? 1_000_000 : 0) + photo * 10 + Int(size.width)
        }
        return device.formats
            .filter { format in
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return size.width * 3 == size.height * 4 && size.width <= 4100
                    && CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            }
            .max { score($0) < score($1) }
    }

    private func configure(lens: Lens, resolution: Resolution, fps: Int, stabilization: Bool) throws -> AVCaptureDevice {
        guard let device = lens.device else { throw CameraError.noCamera }
        guard let format = CameraEngine.format(for: device, lens: lens, resolution: resolution, fps: fps) else {
            throw CameraError.noLogFormat("\(lens.rawValue) at \(resolution.rawValue) \(fps) fps")
        }

        let tenBit = CameraEngine.isTenBit(format)
        try editSession {
            if session.sessionPreset != .inputPriority { session.sessionPreset = .inputPriority }
            try useInput(device)
            if !session.outputs.contains(videoOutput) {
                guard session.canAddOutput(videoOutput) else { throw CameraError.noCamera }
                session.addOutput(videoOutput)
            }
            try editDevice(device) {
                device.activeFormat = format
                device.activeColorSpace = tenBit ? .HLG_BT2020 : .sRGB
                let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
                // One tone curve for the whole picture grades better than local HDR processing.
                if format.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = true }
                device.isSubjectAreaChangeMonitoringEnabled = false
                setZoom(device, lens: lens)
            }
            try setPixels(tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                          lens: lens)
            if let connection = videoOutput.connection(with: .video), connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = stabilization ? .standard : .off
            }
        }
        return device
    }

    private func useInput(_ device: AVCaptureDevice) throws {
        guard videoInput?.device != device else { return }
        let input = try AVCaptureDeviceInput(device: device)
        // The next camera may not have depth.
        if photoOutput.isPortraitEffectsMatteDeliveryEnabled { photoOutput.isPortraitEffectsMatteDeliveryEnabled = false }
        if photoOutput.isDepthDataDeliveryEnabled { photoOutput.isDepthDataDeliveryEnabled = false }
        let old = videoInput
        if let old { session.removeInput(old) }
        guard session.canAddInput(input) else {
            if let old { session.addInput(old) }
            throw CameraError.noCamera
        }
        session.addInput(input)
        videoInput = input
    }

    // MARK: RAW frames

    /// RAW needs different settings on different phones, so there are three setups. Each is safer and slower:
    /// 0 = fast captures at a fixed frame rate, 1 = normal captures, 2 = also a restart, one capture at a time.
    /// The one that works is remembered.
    private static let lastRawStep = 2

    private func configureRaw(lens: Lens, resolution: Resolution, fps: Int) throws -> AVCaptureDevice {
        guard let device = lens.device else { throw CameraError.noCamera }
        if rawStep == 2, session.isRunning { try? guarded { session.stopRunning() } }
        // The normal video stays connected: it fills the preview until the first RAW frame arrives.
        try usePhotoFormat(device)
        try editSession {
            if photoOutput.isAppleProRAWEnabled { photoOutput.isAppleProRAWEnabled = false }
            photoOutput.maxPhotoQualityPrioritization = .balanced
        }
        try? setPixels(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, lens: lens)
        if let connection = videoOutput.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        // Sensor data comes in 12 MP only, also on the 48 MP camera.
        let sizes = device.activeFormat.supportedMaxPhotoDimensions.sorted { $0.width < $1.width }
        if let size = sizes.last(where: { $0.width <= 4100 }) ?? sizes.first { photoOutput.maxPhotoDimensions = size }
        setFastCapture(rawStep == 0, zeroLag: rawStep < 2)

        let full = resolution == .openGate
        dataQueue.async { [self] in
            // 1080p is scaled down from the 4K cut, which also makes it cleaner.
            rawSize = full ? (4032, 3024) : (3840, 2160)
            rawEmpty = 0
        }
        guard let format = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }) else { throw CameraError.noRaw(lens.rawValue) }
        rawFormat = format

        try editDevice(device) {
            setZoom(device, lens: lens)
            let rate = Double(fps)
            if rawStep == 0, device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= rate && rate <= $0.maxFrameRate + 0.01
            }) {
                // Also stops auto exposure from choosing a shutter slower than one frame.
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            }
        }
        return device
    }

    private func setFastCapture(_ fast: Bool, zeroLag: Bool) {
        if !fast, photoOutput.isResponsiveCaptureSupported, photoOutput.isResponsiveCaptureEnabled {
            photoOutput.isResponsiveCaptureEnabled = false
        }
        if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = zeroLag }
        if fast, photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
    }

    private func startRaw() {
        guard rawWanted, rawFormat != 0, videoInput != nil, !rawRunning else { return }
        rawRunning = true
        rawFailures = 0
        rawGood = 0
        requestRaw()
    }

    /// Keeps a few RAW captures running all the time. Runs on sessionQueue.
    private func requestRaw() {
        // One at a time until the camera has shown that it works.
        let target = rawGood < 3 || rawStep == 2 ? 1 : rawStep == 0 ? rawTarget : min(rawTarget, 4)
        while rawRunning, rawIDs.count < target {
            guard session.isRunning, photoOutput.connection(with: .video)?.isActive == true,
                  photoOutput.availableRawPhotoPixelFormatTypes.contains(rawFormat) else {
                rawError = "the camera is busy"
                rawRunning = false      // checkRaw starts it again
                return
            }
            let settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
            settings.photoQualityPrioritization = .speed
            settings.flashMode = .off
            if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported {
                settings.isShutterSoundSuppressionEnabled = true
            }
            rawIDs.insert(settings.uniqueID)
            do {
                try guarded { photoOutput.capturePhoto(with: settings, delegate: self) }
            } catch {
                rawError = error.localizedDescription
                return nextRawStep()
            }
        }
    }

    private func rawEnded(_ id: Int64, error: Error?) {
        guard rawIDs.remove(id) != nil, rawRunning else { return }      // from before a change
        guard let error else {
            rawFailures = 0
            rawGood += 1
            rawLastGood = Date()
            measureRaw()
            if rawGood == 30 { UserDefaults.standard.set(rawStep, forKey: "rawStep") }
            requestRaw()
            return
        }
        rawError = CameraEngine.describe(error)
        rawFailures += 1
        if rawFailures >= (rawGood == 0 ? 4 : 12) { return nextRawStep() }
        // The camera often needs a moment after a change.
        sessionQueue.asyncAfter(deadline: .now() + 0.3) { self.requestRaw() }
    }

    /// RAW runs at full speed for three seconds, to see which frame rate this phone can hold.
    private func measureRaw() {
        if !rawProbed, rawProbe == nil, rawGood >= 6 {
            rawProbe = (Date(), 0)
            rawTarget = 5
            return
        }
        guard var probe = rawProbe else { return }
        probe.count += 1
        rawProbe = probe
        let seconds = Date().timeIntervalSince(probe.start)
        guard seconds > 3 else { return }
        rawProbe = nil
        rawProbed = true
        rawTarget = 2
        let rate = Double(probe.count) / seconds
        Diagnostics.shared.note(String(format: "RAW speed %.1f fps, step %d", rate, rawStep))
        DispatchQueue.main.async { self.rawMeasured(rate) }
    }

    private func rawMeasured(_ rate: Double) {
        isCheckingRaw = false
        guard usesRaw else { return }
        guard let best = [30, 25, 24].first(where: { Double($0) <= rate * 1.04 }) else {
            leaveRaw("RAW reaches only \(Int(rate)) fps on this phone, so the video would stutter. Switched to Standard, which also records log.")
            return
        }
        if fps > best {
            message = "RAW runs at \(best) fps on this phone."
            setFPS(best)
        }
    }

    /// Tries the next safer setup, or gives up with the real reason.
    private func nextRawStep() {
        rawRunning = false
        rawWanted = false
        Diagnostics.shared.note("RAW step \(rawStep) failed: \(rawError)")
        if rawStep < CameraEngine.lastRawStep {
            rawStep += 1
            DispatchQueue.main.async {
                guard self.usesRaw else { return }
                self.stopRecording()
                self.applyFormat()
            }
        } else {
            rawStep = 0
            UserDefaults.standard.removeObject(forKey: "rawStep")
            let text = "RAW did not work on this camera: \(rawError). Switched to Standard."
            DispatchQueue.main.async { self.leaveRaw(text) }
        }
    }

    /// Runs every second in RAW mode. Restarts captures that stopped without an error.
    private func checkRaw() {
        guard rawWanted, session.isRunning, !session.isInterrupted else {
            rawLastGood = Date()
            return
        }
        if Date().timeIntervalSince(rawLastGood) > 5 { return nextRawStep() }
        if !rawRunning { startRaw() }
    }

    private static func describe(_ error: Error) -> String {
        let error = error as NSError
        var codes = "\(error.code)"
        if let inner = error.userInfo[NSUnderlyingErrorKey] as? NSError { codes += " / \(inner.code)" }
        return "\(error.localizedDescription) (\(codes))"
    }

    private func setRawTarget(_ count: Int) {
        sessionQueue.async { [self] in
            rawTarget = count
            requestRaw()
        }
    }

    private func leaveRaw(_ text: String) {
        guard captureMode == .raw else { return }
        stopRecording()
        captureMode = .standard
        isCheckingRaw = false
        UserDefaults.standard.set(CaptureMode.standard.rawValue, forKey: "captureMode")
        message = text
        updateLenses()
        applyFormat()
    }

    private func setPixels(_ type: OSType, lens: Lens, isPreview: Bool = false) throws {
        guard videoOutput.availableVideoPixelFormatTypes.contains(type) else {
            throw CameraError.noLogFormat(lens.rawValue)
        }
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(type)]
        // Photo modes only show these frames: a late one is dropped, and they have the size of the screen.
        // A recording needs every frame in full size.
        videoOutput.alwaysDiscardsLateVideoFrames = isPreview
        if isPreview {
            videoOutput.automaticallyConfiguresOutputBufferDimensions = false
            videoOutput.deliversPreviewSizedOutputBuffers = true
        } else if !videoOutput.automaticallyConfiguresOutputBufferDimensions {
            videoOutput.deliversPreviewSizedOutputBuffers = false
            videoOutput.automaticallyConfiguresOutputBufferDimensions = true
        }
    }

    /// Call with the device locked.
    private func setZoom(_ device: AVCaptureDevice, lens: Lens) {
        let zoom = CameraEngine.baseZoom(device, lens)
        device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
    }

    static func isTenBit(_ format: AVCaptureDevice.Format) -> Bool {
        CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            && format.supportedColorSpaces.contains(.HLG_BT2020)
    }

    /// Finds the best format for what the user picked: 10-bit HLG, or 8-bit when slow motion has nothing better.
    private static func format(for device: AVCaptureDevice, lens: Lens, resolution: Resolution, fps: Int) -> AVCaptureDevice.Format? {
        func maxRate(_ format: AVCaptureDevice.Format) -> Double {
            format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        func score(_ format: AVCaptureDevice.Format) -> Double {
            var value = 0.0
            if isTenBit(format) { value += 1000 }
            if lens == .wide2x, format.secondaryNativeResolutionZoomFactors.contains(2) { value += 500 }
            if !format.isVideoBinned { value += 100 }
            return value - maxRate(format) / 10      // no faster than needed
        }
        return device.formats
            .filter { format in
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return size.width == resolution.width && size.height == resolution.height
                    && (isTenBit(format) || fps > 60)
                    && format.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate + 0.01
                    }
            }
            .max { score($0) < score($1) }
    }

    // MARK: Photo setup

    /// The zoom at which a camera shows what the button of this lens says.
    static func baseZoom(_ device: AVCaptureDevice, _ lens: Lens) -> CGFloat {
        let own: CGFloat = lens == .wide2x ? 2 : 1
        guard device.isVirtualDevice, let first = device.virtualDeviceSwitchOverVideoZoomFactors.first else { return own }
        return CGFloat(truncating: first) * own
    }

    /// The camera made of two lenses, or the front camera that sees depth. nil when this lens has none.
    private static func doubleCamera(for lens: Lens) -> AVCaptureDevice? {
        switch lens {
        case .ultraWide: return nil
        case .wide: return AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
        case .wide2x:
            // Only when it also reads the middle of the 48 MP sensor. Otherwise the picture would be soft.
            guard let device = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) else { return nil }
            let zoom = baseZoom(device, lens)
            return device.formats.contains { $0.secondaryNativeResolutionZoomFactors.contains { abs($0 - zoom) < 0.05 } } ? device : nil
        case .tele: return AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        }
    }

    /// Tries the double camera first. If iOS refuses anything, the single camera works like before.
    private func configureStill(lens: Lens, isPortrait: Bool, depth: Bool, macro: Bool) throws -> AVCaptureDevice {
        if depth || macro, let double = CameraEngine.doubleCamera(for: lens) {
            do {
                return try guarded { try self.configurePhoto(lens: lens, on: double, isPortrait: isPortrait, depth: depth) }
            } catch {
                Diagnostics.shared.note("double camera refused: \(error.localizedDescription)")
            }
        }
        return try configurePhoto(lens: lens, on: lens.device, isPortrait: isPortrait, depth: false)
    }

    private func configurePhoto(lens: Lens, on camera: AVCaptureDevice?, isPortrait: Bool, depth: Bool) throws -> AVCaptureDevice {
        guard let device = camera else { throw CameraError.noCamera }
        try usePhotoFormat(device)
        try editSession {
            if photoOutput.isPortraitEffectsMatteDeliveryEnabled { photoOutput.isPortraitEffectsMatteDeliveryEnabled = false }
            if photoOutput.isDepthDataDeliveryEnabled { photoOutput.isDepthDataDeliveryEnabled = false }
            photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported && !isPortrait
            photoOutput.maxPhotoQualityPrioritization = .quality
            setFastCapture(false, zeroLag: true)
        }
        try setPixels(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, lens: lens, isPreview: true)
        try editDevice(device) {
            setZoom(device, lens: lens)
            // The wide colours of the iPhone. In sRGB strong red and green get cut off.
            if device.activeFormat.supportedColorSpaces.contains(.P3_D65) { device.activeColorSpace = .P3_D65 }
            // The 0.5x lens may help out when the subject is too near.
            if device.isVirtualDevice, !depth, !device.supportedFallbackPrimaryConstituentDevices.isEmpty {
                device.fallbackPrimaryConstituentDevices = device.supportedFallbackPrimaryConstituentDevices
            }
        }
        Diagnostics.shared.note("photo colours \(device.activeColorSpace == .P3_D65 ? "P3" : "sRGB")")

        // 48 MP exists on the main camera only, so ask the camera which sizes it has.
        let sizes = device.activeFormat.supportedMaxPhotoDimensions.sorted { $0.width < $1.width }
        let usual = CMVideoDimensions(width: 4032, height: 3024)
        let normal: CMVideoDimensions = sizes.last(where: { $0.width <= 4100 }) ?? sizes.first ?? usual
        let full: CMVideoDimensions = sizes.last ?? normal
        photoOutput.maxPhotoDimensions = isPortrait ? normal : full
        if depth {
            guard photoOutput.isDepthDataDeliverySupported else { throw CameraError.noCamera }
            try editSession {
                photoOutput.isDepthDataDeliveryEnabled = true
                if photoOutput.isPortraitEffectsMatteDeliverySupported { photoOutput.isPortraitEffectsMatteDeliveryEnabled = true }
            }
            // Depth can limit the zoom, and then the button would show the wrong picture.
            try editDevice(device) { setZoom(device, lens: lens) }
            let zoom = CameraEngine.baseZoom(device, lens)
            guard abs(device.videoZoomFactor - zoom) < 0.05 else { throw CameraError.noCamera }
        }
        if device.isVirtualDevice || depth {
            Diagnostics.shared.note("double camera \(device.localizedName), zoom \(device.videoZoomFactor), depth \(photoOutput.isDepthDataDeliveryEnabled), "
                + "matte \(photoOutput.isPortraitEffectsMatteDeliveryEnabled), up to \(full.width)")
        }
        let raw = photoOutput.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) } ?? 0
        let flash = photoOutput.supportedFlashModes.contains(.on)
        DispatchQueue.main.async { [self] in
            normalPhotoSize = normal
            fullPhotoSize = full
            let own = lens.device?.formats.contains { $0.supportedMaxPhotoDimensions.contains { $0.width > 8000 } } ?? false
            canShoot48 = !isPortrait && (full.width > 8000 || (device.isVirtualDevice && own)) && lens != .wide2x
            photoFormat = raw
            if raw != 0 { UserDefaults.standard.set(true, forKey: "hasProRAW") }
            canShootRaw = !isPortrait && (raw != 0 || (device.isVirtualDevice && UserDefaults.standard.bool(forKey: "hasProRAW")))
            hasFlash = flash
        }
        return device
    }

    private func didConfigure(_ device: AVCaptureDevice, lens: Lens) {
        self.device = device
        rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        isoRange = device.activeFormat.minISO...device.activeFormat.maxISO
        canFocus = (device.isVirtualDevice ? lens.device ?? device : device).isLockingFocusWithCustomLensPositionSupported
        isMacro = false
        tapPoint = nil
        lock.lock()
        aids.mirror = lens == .front
        aids.plain = mode.isStill && calibration == .off
        clipLevel = 0.80
        frame = nil
        backdrop = nil
        lock.unlock()
        if calibration == .off { lastGood = currentSetup }
        isCheckingRaw = usesRaw
        dataQueue.async { [self] in
            reducer?.reset()
            backdropMaker?.reset()
            veilMaker?.reset()
            guideMaker?.reset()
            hazeMeter.reset()
        }
        zoom = 1
        // A new lens starts in auto.
        updateAids()
        updateLook()
        updateFix()
        allAuto()
        updateStorage()
        isReady = true
        let next = afterSetup
        afterSetup = nil
        next?()
    }

    // MARK: Manual controls

    func withDevice(_ change: (AVCaptureDevice) -> Void) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        change(device)
        device.unlockForConfiguration()
    }

    /// Exposure, white balance and focus back to automatic.
    func allAuto() {
        setBrightness(0)
        setExposureMode(.auto)
        setAutoWhiteBalance(true)
        setAutoFocus(true)
    }

    func setExposureMode(_ value: ExposureMode) {
        exposureMode = value
        if value != .auto, takesOwnCamera({ [weak self] in self?.setExposureMode(value) }) { return }
        releaseLock()
        switch value {
        case .auto:
            withDevice { device in
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
            leaveManual()
        case .shutter:
            // 180 degree shutter: the natural amount of motion blur.
            shutter = mode.isStill ? 60 : shutterSpeeds.first { $0 >= cameraRate * 2 } ?? 500
            applyExposure()
        case .manual:
            applyExposure()
        }
    }

    /// Exposure compensation in stops, for Auto and Shutter.
    func setBrightness(_ value: Float) {
        brightness = value
        withDevice { device in
            let safe = min(max(value, device.minExposureTargetBias), device.maxExposureTargetBias)
            device.setExposureTargetBias(safe, completionHandler: nil)
        }
    }

    func setISO(_ value: Float) {
        iso = value
        applyExposure()
    }

    func setShutter(_ value: Int) {
        shutter = value
        applyExposure()
    }

    private func applyExposure() {
        withDevice { device in
            guard device.isExposureModeSupported(.custom) else { return }
            let format = device.activeFormat
            var duration = CMTime(value: 1, timescale: CMTimeScale(mode.isStill ? shutter : max(shutter, cameraRate)))
            duration = CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(duration, format.maxExposureDuration))
            let safeISO = min(max(iso, format.minISO), format.maxISO)
            device.setExposureModeCustom(duration: duration, iso: safeISO, completionHandler: nil)
        }
    }

    /// Simple works like the normal camera, which always follows the light.
    private var locksTake: Bool { lockWhenRecording && !simple }

    /// Keeps exposure, white balance and (in Shutter mode) ISO still during a take.
    /// Waits until the camera has found the right light and colour, otherwise the whole clip has a wrong tint.
    private func lockForTake(waits: Int = 8) {
        if waits > 0, let device, device.isAdjustingExposure || device.isAdjustingWhiteBalance {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if self.isRecording, self.locksTake { self.lockForTake(waits: waits - 1) }
            }
            return
        }
        withDevice { device in
            if exposureMode == .auto, device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            if autoWhiteBalance, device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        }
    }

    private func unlockAfterTake() {
        withDevice { device in
            if exposureMode == .auto, !isLocked, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if autoWhiteBalance, device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
    }

    func setAutoWhiteBalance(_ value: Bool) {
        autoWhiteBalance = value
        if value {
            withDevice { device in
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            }
            leaveManual()
        } else {
            setKelvin(kelvin)
        }
    }

    func setKelvin(_ value: Float) {
        kelvin = value
        autoWhiteBalance = false
        if takesOwnCamera({ [weak self] in self?.setKelvin(value) }) { return }
        withDevice { device in
            guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
            let target = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: value, tint: 0)
            var gains = device.deviceWhiteBalanceGains(for: target)
            let limit = device.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), limit)
            gains.greenGain = min(max(gains.greenGain, 1), limit)
            gains.blueGain = min(max(gains.blueGain, 1), limit)
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
    }

    func setAutoFocus(_ value: Bool) {
        autoFocus = value
        releaseLock()
        if value {
            tapPoint = nil
            withDevice { device in
                device.isSubjectAreaChangeMonitoringEnabled = false
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            }
            leaveManual()
        } else {
            setFocus(focusPosition)
        }
    }

    func setFocus(_ value: Float) {
        focusPosition = value
        autoFocus = false
        if takesOwnCamera({ [weak self] in self?.setFocus(value) }) { return }
        withDevice { device in
            guard device.isLockingFocusWithCustomLensPositionSupported else { return }
            device.setFocusModeLocked(lensPosition: min(max(value, 0), 1), completionHandler: nil)
        }
    }

    /// `point` is 0...1 in the portrait preview, from the top left.
    func focus(at point: CGPoint) {
        releaseLock()
        let x = lens == .front ? 1 - point.x : point.x
        let sensorPoint = CGPoint(x: point.y, y: 1 - x)
        tapPoint = lens == .front ? nil : SIMD2(Float(sensorPoint.x), Float(sensorPoint.y))
        withDevice { device in
            // Focuses once and then stays there. It starts to search again only when the scene changes a lot.
            let once = device.isFocusModeSupported(.autoFocus)
            if autoFocus, device.isFocusPointOfInterestSupported, once || device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = sensorPoint
                device.focusMode = once ? .autoFocus : .continuousAutoFocus
                device.isSubjectAreaChangeMonitoringEnabled = once
            }
            if exposureMode == .auto, !(isRecording && locksTake), device.isExposurePointOfInterestSupported,
               device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposurePointOfInterest = sensorPoint
                device.exposureMode = .continuousAutoExposure
            }
        }
    }

    /// Long press: finds focus and exposure for this point, then holds both until the next tap.
    func lockFocus(at point: CGPoint) {
        focus(at: point)
        lockCount += 1
        isLocked = true
        withDevice { $0.isSubjectAreaChangeMonitoringEnabled = false }
        holdWhenSharp(lockCount, since: Date())
    }

    /// The camera needs a different time for each scene. Locking in the middle of its search would hold a blurred picture.
    private func holdWhenSharp(_ count: Int, since start: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, count == lockCount, isLocked, let device else { return }
            let waited = Date().timeIntervalSince(start)
            if waited < 0.3 || (waited < 3 && (device.isAdjustingFocus || device.isAdjustingExposure)) {
                return holdWhenSharp(count, since: start)
            }
            withDevice { device in
                if self.autoFocus, device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                if self.exposureMode == .auto, device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                // Another lens would have its own focus.
                if device.isVirtualDevice, device.primaryConstituentDeviceSwitchingBehavior != .unsupported {
                    device.setPrimaryConstituentDeviceSwitchingBehavior(.locked, restrictedSwitchingBehaviorConditions: [])
                }
            }
            Diagnostics.shared.note(String(format: "focus locked after %.1f s at %.2f, mode %d", waited, device.lensPosition, device.focusMode.rawValue))
        }
    }

    /// The scene after a tap is a different one now, so the camera looks for focus by itself again. A lock stays.
    @objc private func sceneChanged(_ note: Notification) {
        DispatchQueue.main.async { [self] in
            guard !isLocked, autoFocus, tapPoint != nil || lens == .front, (note.object as? AVCaptureDevice) == device else { return }
            tapPoint = nil
            withDevice { device in
                device.isSubjectAreaChangeMonitoringEnabled = false
                let middle = CGPoint(x: 0.5, y: 0.5)
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = middle }
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                guard exposureMode == .auto, !(isRecording && locksTake) else { return }
                if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = middle }
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            }
        }
    }

    /// The caller sets the new focus and exposure modes.
    private func releaseLock() {
        lockCount += 1
        guard isLocked else { return }
        isLocked = false
        withDevice { device in
            if device.isVirtualDevice, device.primaryConstituentDeviceSwitchingBehavior == .locked {
                device.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
            }
            if autoFocus, device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if exposureMode == .auto, !(isRecording && locksTake),
               device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
        }
    }

    // MARK: Looks

    func select(_ look: Look?) {
        // The green look has dark edges. They come and go with it, unless the slider was moved.
        if look?.id == LUTStore.greenID, edits[.vignette] == 0 {
            edits[.vignette] = LUTStore.greenVignette
        } else if selectedLook?.id == LUTStore.greenID, look?.id != LUTStore.greenID, edits[.vignette] == LUTStore.greenVignette {
            edits[.vignette] = 0
        }
        UserDefaults.standard.set(edits.values, forKey: "edits")
        selectedLook = look
        if photoLog { setPhotoLog(false) }
        UserDefaults.standard.set(look?.id ?? "none", forKey: "look")
        updateLook()
    }

    func setStrength(_ value: Float) {
        strength = value
        updateLook()
    }

    func importLUT(from url: URL) {
        do {
            if let look = try luts.importCube(from: url) { select(look) }
        } catch {
            message = error.localizedDescription
        }
    }

    func deleteLUT(_ look: Look) {
        if selectedLook == look { select(luts.defaultLook) }
        luts.delete(look)
    }

    // MARK: Edits

    /// Blur needs normal video frames.
    var canBlur: Bool { !usesRaw && mode != .slowMotion }

    /// There is a LUT or an edit on screen.
    var hasLook: Bool { !simple && !usesPhotoLog && (selectedLook != nil || !edits.isEmpty) }

    /// The video file gets what is on screen. Off = flat log.
    var savesLook: Bool { simple || (saveLUTInVideo && hasLook) }

    func setEdit(_ tool: EditTool, _ value: Float) {
        // The first edit ever switches saving on, so the change is not missing in the clip.
        if edits.isEmpty, value != 0, !UserDefaults.standard.bool(forKey: "knowsEdits") {
            UserDefaults.standard.set(true, forKey: "knowsEdits")
            saveLUTInVideo = true
        }
        edits[tool] = value
        UserDefaults.standard.set(edits.values, forKey: "edits")
        updateLook()
    }

    func resetEdits() {
        edits = Edits()
        UserDefaults.standard.removeObject(forKey: "edits")
        updateLook()
    }

    /// What has to be mixed into one LUT. nil = the selected LUT can be used as it is.
    private struct Recipe {
        let edits: Edits
        let base: LUTTable?      // the picture without a LUT: normal in photos, flat log in video
        let look: LUTTable?
        let strength: Float

        func table() -> LUTTable {
            let graded = edits.combined(with: look ?? base, strength: look == nil ? 1 : strength)
            guard look != nil, strength < 1, let base,
                  case .float(let size, var rgb) = graded,
                  case .float(_, let plain) = edits.combined(with: base, strength: 1),
                  case .float(_, let full) = edits.combined(with: look, strength: 1) else { return graded }
            for i in rgb.indices { rgb[i] = plain[i] + (full[i] - plain[i]) * strength }
            return .float(size: size, rgb: rgb)
        }
    }

    /// No LUT with a taste of its own and no edits.
    var isNaturalLook: Bool {
        simple || (!edits.changesColor && (selectedLook == nil || selectedLook?.id == luts.natural?.id))
    }

    private var recipe: Recipe? {
        guard !simple, !usesPhotoLog else { return nil }
        let isPhoto = mode.isStill
        guard edits.changesColor || (isPhoto && selectedLook != nil && strength < 1)
                || (isPhoto && selectedLook == nil && !edits.isEmpty) else { return nil }
        return Recipe(edits: edits, base: isPhoto ? luts.natural.flatMap { luts.table(for: $0) } : nil,
                      look: selectedLook.flatMap { luts.table(for: $0) }, strength: strength)
    }

    private func updateLook() {
        var state = LookState()
        if usesPhotoLog {
            // The preview shows the same flat log that is saved.
            state.lut = processor.flatMap { LUTStore.photoLog(device: $0.device) }
        } else if simple {
            // Photos are normal pictures already. Video becomes one with the Natural LUT.
            if let processor, !mode.isStill, let natural = luts.natural {
                state.lut = luts.texture(for: natural, device: processor.device)
                if enhance {
                    if simpleLUT == nil, let table = luts.table(for: natural) {
                        var more = Edits()
                        // Measured next to the iPhone's own picture: a little darker, so white clothes and walls keep detail.
                        more[.vibrance] = 0.3
                        more[.contrast] = 0.06
                        more[.exposure] = -0.14
                        more[.highlights] = -0.35
                        if case .float(let size, let rgb) = more.combined(with: table, strength: 1) {
                            simpleLUT = LUTStore.texture(size: size, rgb: rgb, device: processor.device)
                        }
                    }
                    state.lut = simpleLUT ?? state.lut
                }
            }
        } else {
            state.sharpen = edits[.sharpness]
            state.vignette = edits[.vignette]
            state.blur = canBlur ? edits[.blur] : 0
            if recipe != nil {
                lock.lock()
                state.lut = look.lut        // stays until the new one is ready
                state.strength = look.strength
                lock.unlock()
                bake()
            } else if let processor, let selectedLook {
                state.lut = luts.texture(for: selectedLook, device: processor.device)
                state.strength = strength
            }
        }
        // The live picture shows the blur around people. The photo itself also knows other things.
        if mode == .portrait { state.blur = PortraitBlur.previewAmount(fStop) }
        lock.lock()
        look = state
        lock.unlock()
        updateFix()
    }

    /// Makes the mixed LUT off the main thread. While a slider moves, only the newest values are used.
    private func bake() {
        guard let recipe, let device = processor?.device else { return }
        if isBaking {
            bakeAgain = true
            return
        }
        isBaking = true
        bakeQueue.async {
            var texture: MTLTexture?
            if case .float(let size, let rgb) = recipe.table() {
                texture = LUTStore.texture(size: size, rgb: rgb, device: device)
            }
            DispatchQueue.main.async {
                self.isBaking = false
                if let texture, self.recipe != nil {
                    self.lock.lock()
                    self.look.lut = texture
                    self.look.strength = 1
                    self.lock.unlock()
                }
                if self.bakeAgain {
                    self.bakeAgain = false
                    self.bake()
                }
            }
        }
    }

    private func updateAids() {
        lock.lock()
        aids.zebra = showZebra ? clipLevel : 0
        aids.peaking = showPeaking
        lock.unlock()
    }

    /// Goes up with every new camera frame.
    var frameNumber: Int {
        lock.lock()
        defer { lock.unlock() }
        return frameCount
    }

    func latestFrame() -> (source: FrameSource, backdrop: Backdrop?, fix: LensFix, look: LookState, aids: PreviewAids)? {
        lock.lock()
        defer { lock.unlock() }
        guard let frame else { return nil }
        return (frame, backdrop, frameFix, look, aids)
    }

    /// A small log picture of the current scene, made off the main thread.
    private func sampleScene(_ completion: @escaping (ThumbnailScene) -> Void) {
        guard let current = latestFrame() else { return }
        switch current.source {
        case .video(let buffer, _):
            DispatchQueue.global(qos: .utility).async {
                if let scene = ThumbnailScene(frame: buffer, mirror: current.aids.mirror) { completion(scene) }
            }
        case .normal(let buffer):
            DispatchQueue.global(qos: .utility).async {
                if let scene = ThumbnailScene(frame: buffer, mirror: current.aids.mirror, eightBit: true) { completion(scene) }
            }
        case .log(let texture):
            processor?.shrink(texture, side: ThumbnailScene.side) { pixels in
                DispatchQueue.global(qos: .utility).async {
                    completion(ThumbnailScene(logPixels: pixels, mirror: current.aids.mirror))
                }
            }
        }
    }

    /// Makes a small picture of the current scene with each LUT applied.
    func makeThumbnails(for looks: [Look], completion: @escaping ([String: CGImage]) -> Void) {
        let natural = luts.natural.flatMap { luts.table(for: $0) }
        let jobs = looks.compactMap { look in luts.table(for: look).map { (look.id, $0) } }, log = mode.isStill ? LogPhoto.preview : nil
        sampleScene { scene in
            var images: [String: CGImage] = ["log": scene.image(with: log), "none": scene.image(with: natural)].compactMapValues { $0 }
            for (id, table) in jobs { images[id] = scene.image(with: table) }
            DispatchQueue.main.async { completion(images) }
        }
    }

    // MARK: Recording

    /// The big button and the volume buttons.
    func shutterPressed() {
        if isRecording { stopRecording() } else { startAfterTimer() }
    }

    private func startRecording() {
        guard isReady, !isSaving, !isCheckingRaw, let processor else { return }
        guard CameraEngine.freeBytes() > 500_000_000 else {
            message = "Not enough free space to record."
            return
        }
        let settings = RecordingSettings(
            width: Int(cameraResolution.width),
            height: Int(cameraResolution.height),
            fps: clipRate,
            rotationAngle: rotation?.videoRotationAngleForHorizonLevelCapture ?? 90,
            savesLook: savesLook,
            timing: timing,
            audioSettings: audioSettings)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let kind = (mode == .slowMotion ? "SLOW_" : mode == .timeLapse ? "LAPSE_" : "")
            + (simple ? "VIDEO" : savesLook ? "LUT" : "LOG")
        let name = "AKAAR_\(kind)_\(formatter.string(from: Date())).mov"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name)

        isRecording = true
        recordSeconds = 0
        recordStart = Date()
        if locksTake { lockForTake() }
        if usesRaw { setRawTarget(5) }
        dataQueue.async { [self] in
            do {
                recorder = try VideoRecorder(url: url, settings: settings, processor: processor, queue: dataQueue)
            } catch {
                let text = error.localizedDescription
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.recordStart = nil
                    self.unlockAfterTake()
                    self.message = text
                }
            }
        }
    }

    /// Uncompressed 48 kHz sound, nil when there is no microphone or the mode has no sound.
    private var audioSettings: [String: Any]? {
        guard mode == .video, let connection = audioOutput.connection(with: .audio) else { return nil }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: min(max(connection.audioChannels.count, 1), 2),
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    /// Frame rate of the finished clip. Slow motion and time-lapse play at up to 30.
    private var clipRate: Int { mode == .video ? fps : min(fps, 30) }

    private var timing: Timing {
        switch mode {
        case .slowMotion: return .slow
        case .timeLapse: return .lapse(interval: lapseInterval)
        case .video, .photo, .portrait: return usesRaw ? .even : .live
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        keepShotImage()
        isRecording = false
        isSaving = true
        recordStart = nil
        unlockAfterTake()
        setRawTarget(2)
        beginBackgroundTask()
        dataQueue.async { [self] in
            guard let finished = recorder else {
                DispatchQueue.main.async { self.saveEnded(nil) }
                return
            }
            recorder = nil
            finished.finish { result in
                let dropped = finished.droppedFrames
                let places = finished.lost.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                Diagnostics.shared.note("clip: \(finished.writtenFrames) frames, missed \(dropped) (\(places)), heat \(ProcessInfo.processInfo.thermalState.rawValue)")
                switch result {
                case .success(let url):
                    self.saveToPhotos(url, dropped: dropped, places: places)
                case .failure(let error):
                    let text = error.localizedDescription
                    DispatchQueue.main.async { self.saveEnded(text) }
                }
            }
        }
    }

    /// The small picture for the last-shot button.
    private func keepShotImage() {
        shotImage = nil
        let recipe = self.recipe
        let table = usesPhotoLog ? LogPhoto.preview : (simple ? luts.natural : selectedLook).flatMap { luts.table(for: $0) }
        sampleScene { scene in
            let image = scene.image(with: recipe?.table() ?? table)
            DispatchQueue.main.async { self.shotImage = image }
        }
    }

    private func setLastShot(_ id: String?, isVideo: Bool) {
        guard let id else { return }
        DispatchQueue.main.async { self.lastShot = Shot(id: id, isVideo: isVideo, image: self.shotImage) }
    }

    func forgetLastShot() { lastShot = nil }

    private func saveToPhotos(_ url: URL, dropped: Int, places: String) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.saveEnded("Photos access is off. The clip is in Files > On My iPhone > Akaar Cam.")
                }
                return
            }
            var id: String?
            PHPhotoLibrary.shared().performChanges({
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .video, fileURL: url, options: options)
                id = request.placeholderForCreatedAsset?.localIdentifier
            }, completionHandler: { success, _ in
                if success { self.setLastShot(id, isVideo: true) }
                var text: String?
                if !success {
                    text = "Could not save to Photos. The clip is in Files > On My iPhone > Akaar Cam."
                } else if dropped > 5 {
                    text = "Saved, but \(dropped) frames were missed (\(places)). Let the phone cool down or try 1080p."
                }
                DispatchQueue.main.async { self.saveEnded(text) }
            })
        }
    }

    // MARK: Photos

    private func startAfterTimer() {
        guard isReady, !isSaving else { return }
        if countdown > 0 { return cancelCountdown() }
        guard timerSeconds > 0 else { return shoot() }
        countdown = timerSeconds
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.countdown -= 1
            if self.countdown <= 0 {
                self.cancelCountdown()
                self.shoot()
            }
        }
    }

    private func shoot() {
        guard calibration == .off else { return }
        if mode.isStill { takePhoto() } else { startRecording() }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdown = 0
    }

    private func takePhoto() {
        guard mode.isStill, isReady, !isSaving else { return }
        keepShotImage()
        isSaving = true
        if usesNight, takeNightPhoto() { return }
        takeSinglePhoto()
    }

    /// Several photos in the dark, put together into one. Returns false when this camera cannot do it.
    private func takeNightPhoto() -> Bool {
        guard let device, !device.isVirtualDevice, nightCamera == nil else { return false }
        let times: [Lens: Double] = [.ultraWide: 0.16, .wide: 0.12, .wide2x: 0.08, .front: 0.10]     // what stays sharp in a hand
        let format = device.activeFormat
        guard let plan = NightPlan(wanted: nightLight, hand: times[lens] ?? 0.06, isResting: restMeter.isResting, iso: format.minISO...format.maxISO,
                                   seconds: format.minExposureDuration.seconds...format.maxExposureDuration.seconds,
                                   most: photoOutput.maxBracketedCapturePhotoCount) else { return false }
        nightStep = .hold
        // Focus and colour must not change in the middle of the series.
        let focusBefore = device.focusMode, colourBefore = device.whiteBalanceMode
        withDevice { device in
            if focusBefore == .continuousAutoFocus, device.isFocusModeSupported(.locked) { device.focusMode = .locked }
            if colourBefore == .continuousAutoWhiteBalance, device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        }
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let camera = NightCamera(output: photoOutput, queue: sessionQueue, plan: plan, size: normalPhotoSize) { [weak self] series in
            guard let self else { return }
            nightCamera = nil
            if device == self.device {
                withDevice { device in
                    if focusBefore == .continuousAutoFocus, self.autoFocus, !self.isLocked { device.focusMode = focusBefore }
                    if colourBefore == .continuousAutoWhiteBalance, self.autoWhiteBalance { device.whiteBalanceMode = colourBefore }
                }
            }
            guard let series else {
                // Better a normal photo than none.
                nightStep = .none
                return takeSinglePhoto()
            }
            nightStep = .merge
            beginBackgroundTask()
            let isOpen = UIApplication.shared.applicationState == .active
            DispatchQueue.global(qos: .userInitiated).async {
                let began = Date()
                let data: Data? = autoreleasepool {
                    guard let result = NightStack.merge(series.frames, wanted: plan.wanted) else { return nil }
                    Diagnostics.shared.note("night: \(result.note)")
                    let properties = CameraEngine.nightProperties(series.properties, plan: plan, photos: series.frames.count, angle: Int(angle.rounded()))
                    return (isOpen ? result.file(properties: properties, context: CIContext(options: [.cacheIntermediates: false])) : nil)
                        ?? result.file(properties: properties, context: CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false]))
                }
                Diagnostics.shared.note(String(format: "night photo made in %.1f s, %d kB", Date().timeIntervalSince(began), (data?.count ?? 0) / 1000))
                DispatchQueue.main.async {
                    self.nightStep = .none
                    if let data { self.photoReady(data, isRaw: false) } else { self.takeSinglePhoto() }
                }
            }
        }
        nightCamera = camera
        let mirrored = lens == .front && mirrorSelfies
        sessionQueue.async { [self] in
            if let connection = photoOutput.connection(with: .video) { turn(connection, angle, mirrored: mirrored) }
            camera.start()
        }
        return true
    }

    /// The data of one photo, with the time of all of them.
    private static func nightProperties(_ one: [String: Any], plan: NightPlan, photos: Int, angle: Int) -> [String: Any] {
        var all = one
        var exif = all[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifExposureTime as String] = plan.seconds * Double(plan.count * plan.groups)
        exif[kCGImagePropertyExifISOSpeedRatings as String] = [Int(plan.iso.rounded())]
        exif[kCGImagePropertyExifShutterSpeedValue as String] = nil
        all[kCGImagePropertyExifDictionary as String] = exif
        all[kCGImagePropertyMakerAppleDictionary as String] = nil       // belongs to the single photo
        if all[kCGImagePropertyOrientation as String] == nil { all[kCGImagePropertyOrientation as String] = [0: 1, 90: 6, 180: 3, 270: 8][angle] ?? 6 }
        return all
    }

    private func takeSinglePhoto() {
        let raw = usesPhotoRaw ? photoFormat : 0
        let size = photoSize == .full && canShoot48 ? fullPhotoSize : normalPhotoSize
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let flash = flashOn && hasFlash, mirrored = lens == .front && mirrorSelfies
        sessionQueue.async { [self] in
            guard session.isRunning, let connection = photoOutput.connection(with: .video), connection.isActive else {
                DispatchQueue.main.async { self.saveEnded("The camera is not ready yet.") }
                return
            }
            turn(connection, angle, mirrored: mirrored)
            let settings: AVCapturePhotoSettings
            if raw != 0, photoOutput.availableRawPhotoPixelFormatTypes.contains(raw) {
                settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
            } else if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [
                    AVVideoCodecKey: AVVideoCodecType.hevc,
                    // Fine texture must not be lost before the app has worked on the photo.
                    AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 1.0]
                ])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.maxPhotoDimensions = size
            settings.photoQualityPrioritization = .quality
            if raw == 0, photoOutput.isDepthDataDeliveryEnabled {
                settings.isDepthDataDeliveryEnabled = true
                settings.embedsDepthDataInPhoto = true
                if photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                    settings.isPortraitEffectsMatteDeliveryEnabled = true
                    settings.embedsPortraitEffectsMatteInPhoto = true
                }
            }
            // Two pictures put together would move the spots that Spot Fix repairs.
            if photoOutput.isVirtualDeviceFusionSupported { settings.isAutoVirtualDeviceFusionEnabled = false }
            if photoOutput.supportedFlashModes.contains(.on) { settings.flashMode = flash ? .on : .off }
            stillLock.lock()
            stills.insert(settings.uniqueID)
            stillLock.unlock()
            do {
                try guarded { photoOutput.capturePhoto(with: settings, delegate: self) }
            } catch {
                let text = error.localizedDescription
                DispatchQueue.main.async { self.saveEnded(text) }
            }
        }
    }

    private func isStill(_ id: Int64) -> Bool {
        stillLock.lock()
        defer { stillLock.unlock() }
        return stills.contains(id)
    }

    private func photoTaken(_ photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation() else {
            let text = error?.localizedDescription ?? "The photo could not be taken."
            DispatchQueue.main.async { self.saveEnded(text) }
            return
        }
        let isRaw = photo.isRawPhoto
        DispatchQueue.main.async { self.photoReady(data, isRaw: isRaw) }
    }

    private func photoReady(_ data: Data, isRaw: Bool) {
        do {
            // The camera cannot change until the photo is saved, so this is still the fix of the shot.
            var repair: PhotoRepair?
            if let photoFixer {
                lock.lock()
                let fix = self.fix
                lock.unlock()
                repair = PhotoRepair(fixer: photoFixer, fix: fix, dehaze: fix.dehaze, enhance: usesEnhance, keepsLight: usesPhotoLog)
            }
            if usesPhotoLog {
                DispatchQueue.global(qos: .userInitiated).async {
                    let flat = isRaw ? LogPhoto.make(from: data, repair: repair) : LogPhoto.flat(from: data, repair: repair)
                    self.savePhoto(flat ?? data, lutFailed: false)
                    if flat == nil { DispatchQueue.main.async { self.message = "Log did not work. The original photo was saved." } }
                }
                return
            }
            if logCopy, !isRaw, mode == .photo { saveLogCopy(data, repair: repair) }
            // ProRAW stays untouched. A normal photo gets the LUT that is on screen.
            let recipe = isRaw ? nil : self.recipe
            let table = isRaw || simple ? nil : selectedLook.flatMap { luts.table(for: $0) }
            var effects = isRaw || simple ? PhotoEffects()
                : PhotoEffects(sharpen: edits[.sharpness], vignette: edits[.vignette], blur: edits[.blur])
            if mode == .portrait {
                effects.blur = 0
                effects.stop = fStop
                effects.focus = tapPoint
            }
            effects.adapts = !isRaw && !simple && selectedLook?.id == LUTStore.greenID
            let isPortrait = mode == .portrait, done = effects
            if usesAI, !isRaw, let ai {
                // The camera is free again as soon as the photo is stored. The AI saves it to Photos later.
                // Natural is just a normal photo, there the AI sets light and colour itself.
                let isPlain = isNaturalLook
                let fix = repair?.fix ?? LensFix(), lens = self.lens.camera.rawValue, image = shotImage
                DispatchQueue.global(qos: .userInitiated).async {
                    let graded = isPlain ? nil : recipe?.table() ?? table
                    DispatchQueue.main.async {
                        if ai.add(data, fix: fix, lens: lens, table: graded, effects: done, thumbnail: image) {
                            self.lastShot = Shot(id: "", isVideo: false, image: self.shotImage ?? image)
                            self.saveEnded(nil)
                        } else {
                            self.savePhoto(data, lutFailed: true)
                        }
                    }
                }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let repairs = !isRaw && repair?.isActive == true
                guard repairs || recipe != nil || table != nil || !done.isEmpty || isPortrait else { return self.savePhoto(data, lutFailed: false) }
                let began = Date()
                let graded = PhotoGrader.grade(data, table: recipe?.table() ?? table, strength: 1, effects: done,
                                               repair: repairs ? repair : nil)
                Diagnostics.shared.note(String(format: "photo finished in %.1f s, fix %@, enhance %@", Date().timeIntervalSince(began),
                                               repairs ? "on" : "off", repair?.enhance == true ? "on" : "off"))
                if isPortrait {
                    Diagnostics.shared.note(PortraitBlur.note)
                    if PortraitBlur.foundNothing { DispatchQueue.main.async { self.message = "Nothing to keep sharp was found. Saved without blur." } }
                }
                self.savePhoto(graded ?? data, lutFailed: graded == nil)
            }
        }
    }

    /// The same photo as flat log, for grading later. The normal one goes its own way.
    private func saveLogCopy(_ data: Data, repair: PhotoRepair?) {
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(expirationHandler: end)
        var calm = repair
        calm?.keepsLight = true
        DispatchQueue.global(qos: .utility).async { [calm] in
            let flat = LogPhoto.flat(from: data, repair: calm)
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard let flat, status == .authorized || status == .limited else {
                    Diagnostics.shared.note("no log copy")
                    return DispatchQueue.main.async(execute: end)
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: flat, options: nil)
                }, completionHandler: { _, _ in DispatchQueue.main.async(execute: end) })
            }
        }
    }

    private func savePhoto(_ data: Data, lutFailed: Bool) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.saveEnded("Allow Photos access in Settings to save photos.") }
                return
            }
            var id: String?
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
                id = request.placeholderForCreatedAsset?.localIdentifier
            }, completionHandler: { success, _ in
                if success { self.setLastShot(id, isVideo: false) }
                let text = success ? (lutFailed ? "Saved without the LUT, edits and fixes." : nil) : "The photo could not be saved."
                DispatchQueue.main.async { self.saveEnded(text) }
            })
        }
    }

    private func saveEnded(_ text: String?) {
        isSaving = false
        if let text { message = text }
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackgroundTask() }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Status

    private func startStatusTimer() {
        guard statusTimer == nil else { return }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateStatus()
        }
    }

    private func updateStatus() {
        if let recordStart {
            let seconds = Int(Date().timeIntervalSince(recordStart))
            if seconds != recordSeconds { recordSeconds = seconds }
            dataQueue.async { [self] in
                guard recorder?.hasFailed == true else { return }
                DispatchQueue.main.async { self.stopRecording() }
            }
        }
        if let angle = rotation?.videoRotationAngleForHorizonLevelCapture {
            lock.lock()
            uprightAngle = (Int(angle.rounded()) % 360 + 360) % 360
            lock.unlock()
        }
        statusTicks += 1
        if statusTicks % 4 == 0, usesRaw, isReady { sessionQueue.async { self.checkRaw() } }
        if statusTicks % 20 == 1 { updateStorage() }   // every 5 seconds

        let state = ProcessInfo.processInfo.thermalState
        let hot = state == .serious || state == .critical
        if hot != isHot {
            isHot = hot
            lock.lock()
            isHotForFrames = hot
            lock.unlock()
        }

        if let channel = audioOutput.connection(with: .audio)?.audioChannels.first {
            // Each published value draws the whole screen again, so only real changes count from here on.
            let level = mode == .video ? min(max((channel.averagePowerLevel + 50) / 50, 0), 1) : 0
            if abs(level - audioLevel) > 0.02 { audioLevel = level }
        }
        if showHistogram, statusTicks % 2 == 0 {
            sampleScene { scene in
                let bars = scene.histogram(bars: 48)
                DispatchQueue.main.async { if self.showHistogram { self.histogram = bars } }
            }
        }
        guard let device else { return }
        let near = mode == .photo && lens == .wide && isReady && device.isVirtualDevice && device.activePrimaryConstituent?.deviceType == .builtInUltraWideCamera
        if near != isMacro {
            isMacro = near
            Diagnostics.shared.note("macro \(near)")
            updateFix()
        }
        updateNight(device)
        // Enhance needs to know how much grain there is.
        if enhance, !mode.isStill, abs(log2(max(device.iso, 1) / max(fixedISO, 1))) > 0.2 {
            fixedISO = device.iso
            updateFix()
        }
        if exposureMode == .shutter, !(isRecording && locksTake) {
            // iOS has no shutter priority, so ISO is moved towards the metered level here.
            let offset = device.exposureTargetOffset
            if abs(offset) > 0.15, offset.isFinite {
                iso = min(max(device.iso * pow(2, -offset * 0.5), isoRange.lowerBound), isoRange.upperBound)
                applyExposure()
            }
        }
        if exposureMode == .auto {
            let value = min(max(device.iso, isoRange.lowerBound), isoRange.upperBound)
            if abs(log2(max(value, 1) / max(iso, 1))) > 0.08 { iso = value }
            let seconds = device.exposureDuration.seconds
            if seconds > 0 {
                let speed = 1 / seconds
                let near = shutterSpeeds.min { abs(Double($0) - speed) < abs(Double($1) - speed) } ?? 50
                if near != shutter { shutter = near }
            }
        }
        if autoWhiteBalance {
            let gains = device.deviceWhiteBalanceGains
            let limit = device.maxWhiteBalanceGain
            // The conversion crashes on values outside 1...max.
            if [gains.redGain, gains.greenGain, gains.blueGain].allSatisfy({ $0 >= 1 && $0 <= limit }) {
                let value = device.temperatureAndTintValues(for: gains).temperature
                let new = min(max(value, 2500), 9000)
                if abs(new - kelvin) > 60 { kelvin = new }
            }
        }
        if autoFocus, abs(focusPosition - device.lensPosition) > 0.015 { focusPosition = device.lensPosition }
    }

    /// Is it so dark that one photo would be grainy? Waits about a second, so a hand in front of the lens changes nothing.
    private func updateNight(_ device: AVCaptureDevice) {
        guard mode == .photo, isReady, calibration == .off else {
            if mode != .photo, isDark { leaveDark() }
            return
        }
        guard !isSaving, countdown == 0, exposureMode == .auto else { return }
        let seconds = Float(device.exposureDuration.seconds), offset = device.exposureTargetOffset
        guard seconds.isFinite, seconds > 0, offset.isFinite else { return }
        // A locked exposure stays what it is.
        let light = device.iso * seconds * (isLocked ? 1 : pow(2, min(max(-offset, -1), 4)))
        nightLight = isDark ? nightLight * 0.4 + light * 0.6 : light
        // The other cameras have smaller sensors or darker lenses.
        let limit: Float = lens == .wide || lens == .wide2x ? 28 : 18
        if light > limit { darkTicks = min(darkTicks + 1, 4) } else if light < limit * 0.65 { darkTicks = max(darkTicks - 1, 0) }
        if darkTicks == 4, !isDark, !isMacro {
            Diagnostics.shared.note(String(format: "dark, light %.0f", light))
            changeForLight { isDark = true }
            restMeter.start()
        } else if darkTicks == 0, isDark, autoFocus, autoWhiteBalance, !isLocked {
            Diagnostics.shared.note(String(format: "no longer dark, light %.0f", light))
            changeForLight { leaveDark() }
        } else if usesNight, device.isVirtualDevice, !isMacro, !isLocked, afterSetup == nil {
            applyFormat()       // the flash was switched off again
        }
    }

    /// The other camera starts with everything automatic. Nobody asked for the change, so focus and brightness come back.
    private func changeForLight(_ change: () -> Void) {
        let before = usesMacroCamera, point = tapPoint, wasLocked = isLocked, stops = brightness
        change()
        guard usesMacroCamera != before else { return }
        afterSetup = { [weak self] in
            guard let self else { return }
            if stops != 0 { setBrightness(stops) }
            guard let point else { return }
            let place = CGPoint(x: 1 - CGFloat(point.y), y: CGFloat(point.x))
            if wasLocked { lockFocus(at: place) } else { focus(at: place) }
        }
        applyFormat()
    }

    private func leaveDark() {
        isDark = false
        darkTicks = 0
        restMeter.stop()
    }

    private func updateStorage() {
        let free = CameraEngine.freeBytes()
        let bytesPerSecond = Int64(RecordingSettings.bitRate(height: Int(cameraResolution.height), fps: clipRate) / 8)
        let minutes = Int(max(0, free - 200_000_000) / bytesPerSecond / 60)
        if minutes != minutesLeft { minutesLeft = minutes }
        if isRecording, free < 200_000_000 {
            message = "Storage is full. Recording stopped."
            stopRecording()
        }
    }

    #if targetEnvironment(simulator)
    func fakePhotoMode(_ value: CameraMode = .photo) {
        mode = value
        lens = value == .portrait ? .wide2x : .wide
        updateLenses()
        message = nil
        if value == .photo { ai?.fakeWork() }
        isMacro = value == .photo
    }

    func fakeNight() {
        fakePhotoMode()
        ai?.fakeWork(0)
        isMacro = false
        isDark = true
        nightStep = .hold
    }

    func fakeShot() {
        let pixels = (0..<14_400).map { SIMD4<Float>(Float($0 % 120) / 120, 0.5, 0.4, 1) }
        lastShot = Shot(id: "", isVideo: true, image: ThumbnailScene(logPixels: pixels, mirror: false).image(with: nil))
    }
    #endif

    private static func freeBytes() -> Int64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    @objc private func sessionInterrupted() {
        DispatchQueue.main.async { self.stopRecording() }
    }

    @objc private func sessionFailed() {
        DispatchQueue.main.async { self.stopRecording() }
        sessionQueue.async { [self] in
            rawRunning = false
            rawIDs = []
            rawLastGood = Date()
            if didSetUp, !session.isRunning { try? guarded { session.startRunning() } }
            if rawWanted { startRaw() }
        }
    }
}

// MARK: - Frames from the camera and microphone

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput { recorder?.cameraSkipped() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            lock.lock()
            let raw = rawFeed, covered = rawArrived
            let look = self.look, blur = look.blur, angle = uprightAngle
            lock.unlock()
            if raw, covered { return }
            let source: FrameSource
            switch CVPixelBufferGetPixelFormatType(buffer) {
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
                let calm = reduceNoise && processor?.isBehind == false && wallMeter?.isRunning != true
                source = .video(buffer, calm ? reducer?.clean(buffer) : nil)
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: source = .normal(buffer)
            default: return
            }
            if let wallMeter, wallMeter.isRunning {
                wallMeter.add(source)
                let part = wallMeter.progress
                DispatchQueue.main.async { if case .measuring = self.calibration { self.calibration = .measuring(part) } }
            }
            measureSpeed(buffer)
            let fix = completeFix(for: source)
            var behind: Backdrop?
            if blur > 0, !raw {
                var clean: CleanPlanes?
                var eightBit = true
                if case .video(_, let planes) = source {
                    clean = planes
                    eightBit = false
                }
                behind = backdropMaker?.make(from: buffer, clean: clean, eightBit: eightBit, amount: blur, angle: angle, fix: fix)
            }
            lock.lock()
            frame = source
            frameCount += 1
            frameFix = fix
            backdrop = behind
            lock.unlock()
            if raw { return }
            recorder?.append(source, backdrop: behind, fix: fix, look: look, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } else {
            recorder?.appendAudio(sampleBuffer)
        }
    }
}

extension CameraEngine {
    /// How smooth the live picture is, for the problem report. Runs on dataQueue.
    private func measureSpeed(_ buffer: CVPixelBuffer) {
        speedFrames += 1
        let time = Date().timeIntervalSince(speedStart)
        guard time > 15 else { return }
        if time < 20 {
            Diagnostics.shared.note(String(format: "live picture %.1f fps, %d x %d, waiting jobs %d", Double(speedFrames) / time,
                                           CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), processor?.unfinished ?? 0))
        }
        speedStart = Date()
        speedFrames = 0
    }

    /// Adds the haze of this frame to the fix. Runs on dataQueue.
    private func completeFix(for source: FrameSource) -> LensFix {
        let behind = processor?.isBehind == true
        lock.lock()
        var fix = self.fix
        if behind { lastBehind = Date() }
        let strained = isHotForFrames || Date().timeIntervalSince(lastBehind) < 4
        lock.unlock()
        if fix.dehaze > 0 { fix.uniforms.haze = hazeMeter.part(source, slider: fix.dehaze) }
        if fix.uniforms.haze > 0.002 {
            fix.veil = veilMaker?.veil(for: source, every: strained ? 8 : 2)
            if fix.veil == nil { fix.uniforms.haze = 0 }
        } else {
            fix.uniforms.haze = 0
        }
        if fix.uniforms.crisp > 0 {
            fix.guide = guideMaker?.guide(for: source, fix: fix, every: strained ? 4 : 1)
            if fix.guide == nil { fix.uniforms.crisp = 0 }
        }
        return fix
    }
}

// MARK: - RAW frames

extension CameraEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if isStill(photo.resolvedSettings.uniqueID) {
            photoTaken(photo, error: error)
            return
        }
        guard error == nil, let raw = photo.pixelBuffer else { return }
        let time = photo.timestamp
        let metadata = photo.metadata
        dataQueue.async { [self] in
            lock.lock()
            let wanted = rawFeed
            lock.unlock()
            guard wanted else { return }
            guard let developed = developer?.develop(raw, metadata: metadata, size: rawSize) else {
                rawEmpty += 1
                if rawEmpty == 10 {
                    DispatchQueue.main.async { self.leaveRaw("This camera has no RAW at this size. Switched to Standard.") }
                }
                return
            }
            rawEmpty = 0
            let picture = (reduceNoise && processor?.isBehind == false ? reducer?.clean(developed.texture) : nil) ?? developed.texture
            let fix = completeFix(for: .log(picture))
            lock.lock()
            frame = .log(picture)
            frameCount += 1
            frameFix = fix
            backdrop = nil
            let look = self.look
            rawArrived = true
            clipLevel = developed.clip
            if aids.zebra > 0 { aids.zebra = developed.clip }
            lock.unlock()
            recorder?.append(.log(picture), backdrop: nil, fix: fix, look: look, at: time)

            rawCount += 1
            let elapsed = Date().timeIntervalSince(rawCountStart)
            if elapsed > 1 {
                let rate = Int((Double(rawCount) / elapsed).rounded())
                rawCount = 0
                rawCountStart = Date()
                DispatchQueue.main.async { self.rawRate = rate }
            }
        }
    }

    /// Always the last call for a capture, also when it failed.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        if isStill(id) {
            stillLock.lock()
            stills.remove(id)
            stillLock.unlock()
            return
        }
        sessionQueue.async { self.rawEnded(id, error: error) }
    }
}
