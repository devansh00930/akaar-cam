import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var engine: CameraEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                switch engine.mode {
                case .photo: photoSettings
                case .portrait: portraitSettings
                case .video: videoSettings
                case .slowMotion: slowMotionSettings
                case .timeLapse: timeLapseSettings
                }
                if !engine.mode.isStill {
                    Section {
                        timerPicker
                        Toggle("Reels safe area", isOn: $engine.showReelsGuide)
                    } footer: {
                        Text("Keep faces and text inside the dashed box. The guide is not recorded.")
                    }
                    Section {
                        if !engine.simple { Toggle("Lock light and color while recording", isOn: $engine.lockWhenRecording) }
                        if !engine.simple { Toggle("Save LUT and edits in video", isOn: $engine.saveLUTInVideo) }
                    } footer: {
                        if !engine.simple {
                            Text("Off: the video is flat log, the LUT and edits are only for viewing. On: they are saved in the video.")
                        }
                    }
                }
                Section {
                    NavigationLink("Credits") { CreditsView() }
                    ShareLink("Send problem report", items: Diagnostics.shared.files)
                } footer: {
                    Text("The report says what the camera did last. It has no photos or videos.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}

extension SettingsSheet {
    private var photoSettings: some View {
        Section {
            if engine.canShoot48 {
                Picker("Size", selection: Binding(get: { engine.photoSize }, set: { engine.setPhotoSize($0) })) {
                    ForEach(PhotoSize.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            if engine.canShootRaw, !engine.simple {
                Toggle("ProRAW", isOn: Binding(get: { engine.photoRaw }, set: { engine.setPhotoRaw($0) }))
            }
            if !engine.simple {
                Toggle("Log photo", isOn: Binding(get: { engine.photoLog }, set: { engine.setPhotoLog($0) }))
            }
            if !engine.photoLog || engine.simple {
                Toggle("Also save log", isOn: Binding(get: { engine.logCopy }, set: { engine.setLogCopy($0) }))
            }
            Toggle("Mirror selfies", isOn: Binding(get: { engine.mirrorSelfies }, set: { engine.setMirrorSelfies($0) }))
            Toggle("Green look for plants", isOn: Binding(get: { engine.greenPlants }, set: { engine.setGreenPlants($0) }))
            Toggle("Night mode", isOn: Binding(get: { engine.nightMode }, set: { engine.setNightMode($0) }))
            Toggle("Auto macro", isOn: Binding(get: { engine.autoMacro }, set: { engine.setAutoMacro($0) }))
            if engine.hasFlash { Toggle("Flash", isOn: $engine.flashOn) }
            timerPicker
        } footer: {
            Text("Mirror selfies: front photos are saved as you see them on the screen. Also save log: every photo is saved twice, finished and as flat log. Green look for plants: AI Enhance gives leaves and flowers the Lush Green look. Night mode: in the dark the app takes several photos and puts them together into one clean 12 MP photo. Hold still for about a second. Auto macro: the 1x camera takes sharp close-ups with the 0.5x lens. Not with 48 MP, ProRAW or Log. 48 MP works on the 1x camera. ProRAW is saved without a LUT. Log photo: flat 10-bit picture in Apple Log, for grading.")
        }
    }

    private var portraitSettings: some View {
        Section {
            if engine.hasFlash { Toggle("Flash", isOn: $engine.flashOn) }
            timerPicker
        } footer: {
            Text("The live picture shows the blur around people. Things get their blur in the finished photo.")
        }
    }

    private var timerPicker: some View {
        Picker("Timer", selection: $engine.timerSeconds) {
            ForEach(timerChoices, id: \.self) { Text($0 == 0 ? "Off" : "\($0) s").tag($0) }
        }
    }

    @ViewBuilder private var videoSettings: some View {
        if !engine.simple { captureSection }
        Section {
            resolutionPicker
            Picker("Frame rate", selection: Binding(get: { engine.fps }, set: { engine.setFPS($0) })) {
                ForEach(engine.availableFrameRates, id: \.self) { Text("\($0) fps").tag($0) }
            }
            stabilizationToggle.disabled(engine.usesRaw || (engine.stabilization && !engine.stabilizes))
            noiseToggle
        } footer: {
            Text((engine.stabilization && !engine.stabilizes ? "Stabilization is off on this lens while Spot Fix is on. " : "")
                 + "Noise reduction cleans grain in low light. Turn it off for the untouched picture.")
        }
    }

    private var captureSection: some View {
        Section {
            Picker("Capture", selection: Binding(get: { engine.captureMode }, set: { engine.setCaptureMode($0) })) {
                ForEach(CaptureMode.allCases) { Text($0.rawValue).tag($0) }
            }
        } footer: {
            Text("RAW: log made from sensor data, up to 30 fps, no stabilization, uses more battery. 12 MP records the whole sensor in 4:3. Standard: smoother, up to 60 fps.")
        }
    }

    private var slowMotionSettings: some View {
        Section {
            Picker("Speed", selection: Binding(get: { engine.slowRate }, set: { engine.setSlowRate($0) })) {
                ForEach(slowMotionRates, id: \.self) { Text("\($0) fps").tag($0) }
            }
            stabilizationToggle
        } footer: {
            Text("1080p, without sound. The clip is saved already slowed down.")
        }
    }

    private var timeLapseSettings: some View {
        Section {
            Picker("One frame every", selection: Binding(get: { engine.lapseInterval }, set: { engine.setLapseInterval($0) })) {
                ForEach(timeLapseIntervals, id: \.self) { Text("\($0.formatted()) s").tag($0) }
            }
            resolutionPicker
            noiseToggle
        }
    }

    private var noiseToggle: some View {
        Toggle("Noise reduction", isOn: Binding(get: { engine.noiseReduction }, set: { engine.setNoiseReduction($0) }))
    }

    private var resolutionPicker: some View {
        Picker("Resolution", selection: Binding(get: { engine.shownResolution }, set: { engine.setResolution($0) })) {
            ForEach(engine.availableResolutions) { Text($0.rawValue).tag($0) }
        }
    }

    private var stabilizationToggle: some View {
        Toggle("Stabilization", isOn: Binding(get: { engine.stabilizes }, set: { engine.setStabilization($0) }))
    }
}

/// Needed by the licences of the downloaded LUTs.
struct CreditsView: View {
    var body: some View {
        List {
            credit("Ektar 100, Gold 200, Pro 400H, Velvia 50, CineStill 800T, Tri-X 400",
                   "Film simulations from GlassMeter by Glass Works (glass-works.ai). CC BY 4.0")
            credit("M looks", "M-MODE by Monoproxy Studio (https://m-mode.cam). CC BY 4.0")
            credit("Slay Neon", "slay (slaycamera.com). CC BY 4.0")
            credit("Tri-X Classic", "t3mujinpack by João Almeida. MIT License")
            credit("Other free looks", "Clipabay by Black Ribbon Studios, Lightframes, and motion-pack by ANVE. CC0 1.0")
            credit("AI detail", "Real-ESRGAN by Xintao Wang and others. Copyright (c) 2021, Xintao Wang. BSD 3-Clause License")
            credit("AI colour", "Image-Adaptive 3D LUT by Hui Zeng, Jianrui Cai, Lida Li, Zisheng Cao and Lei Zhang. Apache License 2.0")
            Section {
                Text("These LUTs were changed to work on log video. Film names belong to their owners, who are not connected to this app.")
                Link("CC BY 4.0 licence", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/legalcode")!)
            }
            .font(.footnote)
            Section("AI licences") {
                Text(verbatim: licences).font(.caption2)
            }
        }
        .navigationTitle("Credits")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var licences: String {
        Bundle.main.url(forResource: "ai_licences", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    private func credit(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
    }
}
