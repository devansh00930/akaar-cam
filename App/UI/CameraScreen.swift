import SwiftUI
import UIKit

enum Panel: String, CaseIterable, Identifiable {
    case lut = "LUT"
    case edit = "Edit"
    case exposure = "Exposure"
    case whiteBalance = "WB"
    case focus = "Focus"
    case fix = "Lens Fix"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .lut: return "camera.filters"
        case .edit: return "slider.horizontal.3"
        case .exposure: return "plusminus.circle"
        case .whiteBalance: return "thermometer.medium"
        case .focus: return "scope"
        case .fix: return "bandage"
        }
    }
}

/// Says what the photo AI is doing.
private struct AIPill: View {
    @ObservedObject var queue: AIQueue

    var body: some View {
        if let text {
            HStack(spacing: 7) {
                if queue.waiting > 0 { ProgressView().controlSize(.mini).tint(.white) }
                Text(text).lineLimit(1)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.6), in: Capsule())
        }
    }

    private var text: String? {
        if let note = queue.note { return note }
        guard queue.waiting > 0 else { return nil }
        return queue.waiting == 1 ? "AI is working" : "AI is working, \(queue.waiting) photos left"
    }
}

struct CameraScreen: View {
    @ObservedObject var engine: CameraEngine
    @ObservedObject var luts: LUTStore

    @State private var panel: Panel?
    @State private var showSettings = false
    @State private var focusPoint: CGPoint?
    @State private var openShot: Shot?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if engine.permissionDenied {
                permissionView
            } else {
                VStack(spacing: 8) {
                    topBar
                    preview
                    Spacer(minLength: 0)
                }
                VStack(spacing: 0) {
                    Spacer()
                    controls
                }
                if engine.calibration != .off { CalibrationView(engine: engine) }
            }
        }
        #if targetEnvironment(simulator)
        .onAppear(perform: openTestScreen)
        #endif
        .sheet(isPresented: $showSettings) {
            SettingsSheet(engine: engine)
        }
        .fullScreenCover(item: $openShot, onDismiss: { engine.start() }) { shot in
            // The camera rests while a clip plays, so the sound comes from the speaker.
            ShotViewer(shot: shot) { engine.forgetLastShot() }
                .onAppear { engine.stop() }
        }
        .alert("Akaar Cam", isPresented: messageShown) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(engine.message ?? "")
        }
    }

    private var messageShown: Binding<Bool> {
        Binding(get: { engine.message != nil }, set: { if !$0 { engine.message = nil } })
    }

    #if targetEnvironment(simulator)
    /// Lets the simulator check open a screen without touching it.
    private func openTestScreen() {
        switch ProcessInfo.processInfo.environment["AKAAR_SCREEN"] {
        case "lut": panel = .lut
        case "exposure": panel = .exposure
        case "edit":
            panel = .edit
            engine.setEdit(.saturation, 0.3)
        case "simple": engine.setSimple(true)
        case "fix":
            engine.setMode(.photo)
            panel = .fix
        case "calibrate": engine.fakeCalibration()
        case "logphoto":
            engine.setMode(.photo)
            engine.setPhotoLog(true)
            panel = .lut
        case "ai":
            panel = .fix
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { engine.fakePhotoMode() }
        case "portrait": DispatchQueue.main.asyncAfter(deadline: .now() + 3) { engine.fakePhotoMode(.portrait) }
        case "night": DispatchQueue.main.asyncAfter(deadline: .now() + 6) { engine.fakeNight() }
        case "photosettings":
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                engine.fakePhotoMode()
                showSettings = true
            }
        case "photo":
            engine.setMode(.photo)
            engine.fakeShot()
        case "reels":
            engine.showReelsGuide = true
            engine.fakeShot()
        case "settings": showSettings = true
        default: break
        }
    }
    #endif

    // MARK: Top bar

    private var topBar: some View {
        HStack {
            Group {
                if engine.isRecording {
                    HStack(spacing: 6) {
                        Circle().fill(.red).frame(width: 9, height: 9)
                        Text(timeText).monospacedDigit()
                    }
                } else {
                    Text(leftText)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                showSettings = true
            } label: {
                HStack(spacing: 6) {
                    Text(modeText).fixedSize()
                    Image(systemName: "gearshape.fill")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .disabled(engine.isRecording)

            HStack(spacing: 8) {
                if engine.isHot {
                    Image(systemName: "thermometer.high").foregroundStyle(.orange)
                }
                if engine.mode == .video { AudioMeter(level: engine.audioLevel) }
                Text(savedAs)
                    .fontWeight(.bold)
                    .foregroundStyle(.yellow)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.subheadline)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    private var leftText: String {
        if engine.mode.isStill { return "" }
        if engine.isCheckingRaw { return "Checking RAW" }
        return engine.usesRaw ? "RAW \(engine.rawRate) fps" : "\(engine.minutesLeft) min left"
    }

    private var modeText: String {
        switch engine.mode {
        case .portrait:
            return "Portrait  HEIC"
        case .photo:
            return (engine.photoSize == .full && engine.canShoot48 ? PhotoSize.full : .standard).rawValue
                + (engine.usesPhotoRaw ? "  ProRAW" : "  HEIC")
        case .video:
            return "\(engine.shownResolution.rawValue)  \(engine.fps) fps"
        case .slowMotion:
            return "1080p  \(engine.slowRate) fps"
        case .timeLapse:
            return "1 frame / \(engine.lapseInterval.formatted()) s"
        }
    }

    /// What ends up in the file.
    private var savedAs: String {
        if engine.simple { return "SIMPLE" }
        if engine.mode.isStill {
            if engine.usesPhotoRaw { return "RAW" }
            if engine.usesPhotoLog { return "LOG" }
            if engine.usesAI, engine.isNaturalLook { return "AI" }
            return engine.hasLook ? "LUT" : engine.usesAI ? "AI" : engine.usesEnhance ? "ENHANCE" : ""
        }
        return engine.savesLook ? "LUT" : "LOG"
    }

    private var timeText: String {
        String(format: "%02d:%02d", engine.recordSeconds / 60, engine.recordSeconds % 60)
    }

    // MARK: Preview

    private var preview: some View {
        GeometryReader { proxy in
            ZStack {
                PreviewView(engine: engine) { location, isLong in
                    guard proxy.size.width > 0, proxy.size.height > 0 else { return }
                    let point = CGPoint(x: location.x / proxy.size.width, y: location.y / proxy.size.height)
                    if isLong { engine.lockFocus(at: point) } else { engine.focus(at: point) }
                    showFocus(at: location)
                }
                if engine.showGrid { GridLines().allowsHitTesting(false) }
                if engine.showReelsGuide, !engine.mode.isStill { ReelsGuide().allowsHitTesting(false) }
                if !engine.isReady {
                    ProgressView()
                }
                HStack(alignment: .top) {
                    assistButtons
                    Spacer()
                    if engine.showHistogram { HistogramView(bars: engine.histogram) }
                }
                .padding(10)
                .frame(maxHeight: .infinity, alignment: .top)
                if let ai = engine.ai {
                    AIPill(queue: ai)
                        .padding(.top, 52)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    if engine.isMacro {
                        badge("Macro", "camera.macro", isOn: true)
                            .allowsHitTesting(false)
                    }
                    if engine.canNight {
                        Button { engine.setNightMode(!engine.nightMode) } label: {
                            badge(engine.nightMode ? "Night" : "Night off", engine.nightMode ? "moon.fill" : "moon", isOn: engine.nightMode)
                                .padding(8)
                                .contentShape(Rectangle())
                        }
                        .padding(-8)
                        .disabled(engine.isSaving)
                        .accessibilityLabel("Night mode")
                        .accessibilityValue(engine.nightMode ? "On" : "Off")
                    }
                }
                .padding(10)
                .padding(.top, engine.showHistogram ? 76 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                if engine.nightStep != .none {
                    HStack(spacing: 8) {
                        if engine.nightStep == .hold { Image(systemName: "moon.fill") } else { ProgressView().controlSize(.small).tint(.black) }
                        Text(engine.nightStep == .hold ? "Hold still" : "Making night photo")
                    }
                    .font(.headline)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.yellow, in: Capsule())
                    .allowsHitTesting(false)
                }
                if engine.isLocked {
                    Text("AE/AF LOCK")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.yellow, in: Capsule())
                        .padding(.top, 14)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                }
                if engine.countdown > 0 {
                    Text(String(engine.countdown))
                        .font(.system(size: 110, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(radius: 8)
                        .allowsHitTesting(false)
                }
                if let focusPoint {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(.yellow, lineWidth: 1.5)
                        .frame(width: 72, height: 72)
                        .position(focusPoint)
                        .allowsHitTesting(false)
                }
            }
        }
        .aspectRatio(engine.previewAspect, contentMode: .fit)
    }

    private func badge(_ text: String, _ icon: String, isOn: Bool) -> some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.bold))
            .foregroundStyle(isOn ? Color.black : Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isOn ? Color.yellow : Color.black.opacity(0.6), in: Capsule())
    }

    private var assistButtons: some View {
        VStack(spacing: 10) {
            assistButton("Zebra", "line.diagonal", isOn: $engine.showZebra)
            assistButton("Focus peaking", "camera.metering.spot", isOn: $engine.showPeaking)
            assistButton("Histogram", "chart.bar.fill", isOn: $engine.showHistogram)
            assistButton("Grid", "grid", isOn: $engine.showGrid)
            assistButton("Lens Fix", "bandage", isOn: Binding(get: { panel == .fix }, set: { panel = $0 ? .fix : nil }))
            Button { engine.allAuto() } label: {
                Text("AUTO").font(.system(size: 10, weight: .bold)).assistLook(isOn: false)
            }
            .accessibilityLabel("Everything automatic")
        }
    }

    private func assistButton(_ name: String, _ icon: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Image(systemName: icon).font(.system(size: 15, weight: .semibold)).assistLook(isOn: isOn.wrappedValue)
        }
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private func showFocus(at point: CGPoint) {
        focusPoint = point
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            if focusPoint == point { focusPoint = nil }
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 14) {
            if let panel {
                Group {
                    switch panel {
                    case .lut: LUTPanel(engine: engine, luts: luts)
                    case .edit: EditPanel(engine: engine)
                    case .exposure: ExposurePanel(engine: engine)
                    case .whiteBalance: WhiteBalancePanel(engine: engine)
                    case .focus: FocusPanel(engine: engine)
                    case .fix: FixPanel(engine: engine)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            if engine.mode == .portrait, panel == nil { PortraitSlider(engine: engine) }

            HStack(spacing: 6) {
                lastShotButton
                Spacer(minLength: 0)
                ForEach(engine.backLenses) { lens in
                    Button(lensText(lens)) { engine.setLens(lens) }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(engine.lens == lens ? Color.black : Color.white)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(engine.lens == lens ? Color.yellow : Color.white.opacity(0.16), in: Capsule())
                }
                switch engine.mode {
                case .video:
                    if !engine.simple {
                        toggleChip("RAW", isOn: engine.captureMode == .raw) {
                            engine.setCaptureMode(engine.captureMode == .raw ? .standard : .raw)
                        }
                    }
                case .photo:
                    if engine.canShoot48 {
                        toggleChip("48MP", isOn: engine.photoSize == .full) {
                            engine.setPhotoSize(engine.photoSize == .full ? .standard : .full)
                        }
                    }
                    if engine.canShootRaw, !engine.simple {
                        toggleChip("RAW", isOn: engine.photoRaw) { engine.setPhotoRaw(!engine.photoRaw) }
                    }
                case .slowMotion, .timeLapse, .portrait:
                    EmptyView()
                }
                Spacer(minLength: 0)
                Button { engine.flipCamera() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(engine.lens == .front ? Color.black : Color.white)
                        .frame(width: 48, height: 48)
                        .background(engine.lens == .front ? Color.yellow : Color.white.opacity(0.22), in: Circle())
                }
                .accessibilityLabel("Flip camera")
            }
            .lineLimit(1)
            .padding(.horizontal, 14)
            .disabled(engine.isRecording || engine.isSaving)

            if !engine.isRecording {
                HStack(spacing: 16) {
                    ForEach(CameraMode.allCases) { mode in
                        Button(mode.rawValue) { engine.setMode(mode) }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(engine.mode == mode ? Color.yellow : Color.white)
                            .frame(minHeight: 28)
                    }
                }
                .disabled(engine.isSaving)
            }

            HStack(spacing: 0) {
                panelButton(.lut).disabled(engine.simple).opacity(engine.simple ? 0.3 : 1)
                panelButton(.edit).disabled(engine.simple || engine.usesPhotoLog)
                    .opacity(engine.simple || engine.usesPhotoLog ? 0.3 : 1)
                panelButton(.exposure)
                RecordButton(isPhoto: engine.mode.isStill, isRecording: engine.isRecording, isSaving: engine.isSaving) {
                    engine.shutterPressed()
                }
                .disabled(!engine.isReady || engine.isSaving || engine.isCheckingRaw)
                .padding(.horizontal, 6)
                panelButton(.whiteBalance)
                panelButton(.focus)
                simpleButton
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 6)
        .background(Color.black.opacity(0.62).ignoresSafeArea(edges: .bottom))
    }

    /// The chip of the lens in use shows the zoom after a pinch.
    private func lensText(_ lens: Lens) -> String {
        guard engine.lens == lens, engine.zoom > 1.04 else { return lens.rawValue }
        return String(format: "%.1fx", Double(lens.magnification * engine.zoom))
    }

    @ViewBuilder private var lastShotButton: some View {
        if let shot = engine.lastShot {
            Button { openShot = shot } label: {
                Group {
                    if let image = shot.image {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        Image(systemName: shot.isVideo ? "play.fill" : "photo").foregroundStyle(.white)
                    }
                }
                .frame(width: 46, height: 46)
                .background(Color.white.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.7), lineWidth: 1))
            }
            .disabled(engine.mode.isStill && shot.id.isEmpty)      // the AI is still working on it
            .accessibilityLabel("Last shot")
        } else {
            Color.clear.frame(width: 46, height: 46)
        }
    }

    private func toggleChip(_ name: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(name, action: action)
            .font(.footnote.weight(.bold))
            .foregroundStyle(isOn ? Color.white : Color.white.opacity(0.7))
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(isOn ? Color.red : Color.clear, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.4), lineWidth: 1))
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// One tap for normal video: log, LUT, edits and RAW go off, and come back with the next tap.
    private var simpleButton: some View {
        Button {
            engine.setSimple(!engine.simple)
            if engine.simple, panel == .lut || panel == .edit { panel = nil }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: engine.simple ? "video.circle.fill" : "video.circle").font(.title3)
                Text("Simple").font(.caption2)
            }
            .foregroundStyle(engine.simple ? Color.yellow : Color.white)
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .disabled(engine.isRecording || engine.isSaving)
        .accessibilityAddTraits(engine.simple ? .isSelected : [])
    }

    private func panelButton(_ item: Panel) -> some View {
        Button {
            panel = panel == item ? nil : item
        } label: {
            VStack(spacing: 4) {
                Image(systemName: item.icon).font(.title3)
                Text(item.rawValue).font(.caption2)
            }
            .foregroundStyle(panel == item ? Color.yellow : Color.white)
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
    }

    // MARK: No permission

    private var permissionView: some View {
        VStack(spacing: 16) {
            Text("Camera access is off")
                .font(.title3.bold())
            Text("Turn it on in Settings to use Akaar Cam.")
                .foregroundStyle(.secondary)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

/// How strong the background blur is, as an f-number like on a big camera.
struct PortraitSlider: View {
    @ObservedObject var engine: CameraEngine

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Blur").frame(width: 72, alignment: .leading)
                Slider(value: step, in: 0...Float(PortraitBlur.stops.count - 1), step: 1).tint(.yellow)
                Text(text).monospacedDigit().frame(width: 52, alignment: .trailing)
            }
            .font(.footnote)
            Text("Tap what should stay sharp.").font(.caption).foregroundStyle(.white.opacity(0.7))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .disabled(engine.isSaving)
    }

    private var step: Binding<Float> {
        Binding(get: { Float(PortraitBlur.stops.firstIndex(of: engine.fStop) ?? 5) },
                set: { engine.setStop(PortraitBlur.stops[min(max(Int($0.rounded()), 0), PortraitBlur.stops.count - 1)]) })
    }

    private var text: String { "f/" + (engine.fStop == engine.fStop.rounded() ? String(Int(engine.fStop)) : String(format: "%.1f", engine.fStop)) }
}

struct RecordButton: View {
    let isPhoto: Bool
    let isRecording: Bool
    let isSaving: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                if isSaving {
                    ProgressView()
                } else {
                    RoundedRectangle(cornerRadius: isRecording ? 7 : 29)
                        .fill(isPhoto ? Color.white : Color.red)
                        .frame(width: isRecording ? 30 : 58, height: isRecording ? 30 : 58)
                }
            }
        }
        .accessibilityLabel(isPhoto ? "Take photo" : isRecording ? "Stop recording" : "Start recording")
    }
}

struct AudioMeter: View {
    let level: Float

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.2))
            Capsule()
                .fill(level > 0.92 ? Color.red : Color.green)
                .frame(width: 34 * CGFloat(level))
        }
        .frame(width: 34, height: 5)
        .accessibilityLabel("Microphone level")
    }
}

extension View {
    fileprivate func assistLook(isOn: Bool) -> some View {
        frame(width: 40, height: 40)
            .foregroundStyle(isOn ? Color.black : Color.white)
            .background(isOn ? Color.yellow : Color.black.opacity(0.45), in: Circle())
    }
}

struct GridLines: View {
    var body: some View {
        GeometryReader { proxy in
            Path { path in
                for part in [1.0 / 3.0, 2.0 / 3.0] {
                    path.move(to: CGPoint(x: proxy.size.width * part, y: 0))
                    path.addLine(to: CGPoint(x: proxy.size.width * part, y: proxy.size.height))
                    path.move(to: CGPoint(x: 0, y: proxy.size.height * part))
                    path.addLine(to: CGPoint(x: proxy.size.width, y: proxy.size.height * part))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.7)
        }
    }
}

/// Instagram covers the area outside the dashed box with its own buttons and text.
struct ReelsGuide: View {
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let box = CGRect(x: size.width * 0.06, y: size.height * 0.14,
                             width: size.width * 0.88, height: size.height * 0.51)
            ZStack {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(box)
                }
                .fill(Color.black.opacity(0.28), style: FillStyle(eoFill: true))
                Path { $0.addRect(box) }
                    .stroke(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 1.2, dash: [7, 5]))
            }
        }
        .accessibilityHidden(true)
    }
}

struct HistogramView: View {
    let bars: [Float]

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            ForEach(bars.indices, id: \.self) { index in
                Rectangle().fill(Color.white.opacity(0.85)).frame(width: 2, height: 1 + 41 * CGFloat(bars[index]))
            }
        }
        .frame(width: 96, height: 42, alignment: .bottom)
        .padding(6)
        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Histogram")
    }
}
