import SwiftUI
import UniformTypeIdentifiers

// MARK: - LUT

struct LUTPanel: View {
    @ObservedObject var engine: CameraEngine
    @ObservedObject var luts: LUTStore

    @State private var category = ""
    @State private var showImporter = false
    @State private var thumbnails: [String: CGImage] = [:]

    private let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var visibleLooks: [Look] { luts.looks(in: category) }

    var body: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(luts.categories, id: \.self) { name in
                        Button(name) { category = name }
                            .font(.footnote.weight(category == name ? .bold : .regular))
                            .foregroundStyle(category == name ? Color.yellow : Color.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, 16)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if engine.mode.isStill {
                        chip(name: "None", image: thumbnails["none"], selected: engine.selectedLook == nil && !engine.usesPhotoLog) {
                            engine.select(nil)
                        }
                        if engine.mode == .photo {
                            chip(name: "Log", image: thumbnails["log"], selected: engine.photoLog) { engine.setPhotoLog(true) }
                        }
                    } else {
                        chip(name: "Log", image: thumbnails["log"], selected: engine.selectedLook == nil) { engine.select(nil) }
                    }
                    ForEach(visibleLooks) { look in
                        chip(name: look.name, image: thumbnails[look.id], selected: isSelected(look)) {
                            engine.select(look)
                        }
                        .overlay(alignment: .topTrailing) { heart(look) }
                        .contextMenu {
                            if look.fileURL != nil {
                                Button("Delete", role: .destructive) { engine.deleteLUT(look) }
                            }
                        }
                    }
                    Button {
                        showImporter = true
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: "plus")
                                .frame(width: 84, height: 84)
                                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            Text("Import").font(.caption2)
                        }
                        .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }

            if engine.selectedLook != nil, !engine.usesPhotoLog {
                PanelSlider(title: "Strength", value: Binding(get: { engine.strength }, set: { engine.setStrength($0) }),
                            range: 0...1, text: "\(Int((engine.strength * 100).rounded()))%")
            }
        }
        .onAppear {
            category = startCategory
            updateThumbnails()
        }
        .onChange(of: category) { _, _ in updateThumbnails() }
        .onChange(of: luts.categories) { _, names in
            if !names.contains(category) { category = startCategory }
        }
        .onReceive(refresh) { _ in
            // Leave the processor free while recording.
            if !engine.isRecording { updateThumbnails() }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result {
                engine.importLUT(from: url)
                if let look = engine.selectedLook { category = look.category }
            }
        }
    }

    private func isSelected(_ look: Look) -> Bool { engine.selectedLook == look && !engine.usesPhotoLog }

    private var startCategory: String {
        if let look = engine.selectedLook, !luts.isFavorite(look) { return look.category }
        return luts.categories.first ?? ""
    }

    /// On the selected LUT it is a button, on other favorites only a mark.
    @ViewBuilder private func heart(_ look: Look) -> some View {
        let isFavorite = luts.isFavorite(look)
        if isSelected(look) {
            Button { luts.toggleFavorite(look) } label: {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(isFavorite ? Color.red : Color.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.5), in: Circle())
                    .padding(3)
            }
            .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
        } else if isFavorite {
            Image(systemName: "heart.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .shadow(radius: 2)
                .padding(7)
                .allowsHitTesting(false)
        }
    }

    private func updateThumbnails() {
        engine.makeThumbnails(for: visibleLooks) { images in
            thumbnails.merge(images) { _, new in new }
        }
    }

    private func chip(name: String, image: CGImage?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Group {
                    if let image {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        Color.white.opacity(0.14)
                    }
                }
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.yellow : Color.clear, lineWidth: 2))
                Text(name)
                    .font(.caption2)
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.yellow : Color.white)
                    .frame(width: 84)
            }
        }
    }
}

// MARK: - Exposure

struct ExposurePanel: View {
    @ObservedObject var engine: CameraEngine

    var body: some View {
        VStack(spacing: 10) {
            Picker("Exposure", selection: Binding(get: { engine.exposureMode }, set: { engine.setExposureMode($0) })) {
                ForEach(ExposureMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)

            if engine.exposureMode == .manual {
                PanelSlider(title: "ISO", value: Binding(get: { engine.iso }, set: { engine.setISO($0) }),
                            range: engine.isoRange, text: String(Int(engine.iso)))
            } else {
                PanelSlider(title: "Bright", value: Binding(get: { engine.brightness }, set: { engine.setBrightness($0) }),
                            range: -3...3, text: String(format: "%+.1f", engine.brightness))
            }
            if engine.exposureMode == .auto {
                Text("ISO " + String(Int(engine.iso)) + "   1/" + String(engine.shutter))
                    .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
            } else {
                shutterRow
            }
        }
    }

    private var shutterRow: some View {
        ChipRow(title: "Shutter") {
            ForEach(engine.availableShutters, id: \.self) { speed in
                ChipButton(text: "1/" + String(speed), isOn: engine.shutter == speed) { engine.setShutter(speed) }
            }
        }
    }
}

// MARK: - White balance

struct WhiteBalancePanel: View {
    @ObservedObject var engine: CameraEngine

    var body: some View {
        VStack(spacing: 10) {
            AutoToggle(isOn: Binding(get: { engine.autoWhiteBalance }, set: { engine.setAutoWhiteBalance($0) }))
            PanelSlider(title: "Kelvin", value: Binding(get: { engine.kelvin }, set: { engine.setKelvin($0) }),
                        range: 2500...9000, text: String(Int(engine.kelvin / 50) * 50) + "K")
            ChipRow(title: "Light") {
                ForEach(whiteBalancePresets) { preset in
                    ChipButton(text: preset.name, isOn: !engine.autoWhiteBalance && abs(engine.kelvin - preset.kelvin) < 30) {
                        engine.setKelvin(preset.kelvin)
                    }
                }
            }
        }
    }
}

// MARK: - Focus

struct FocusPanel: View {
    @ObservedObject var engine: CameraEngine

    var body: some View {
        VStack(spacing: 10) {
            if engine.canFocus {
                AutoToggle(isOn: Binding(get: { engine.autoFocus }, set: { engine.setAutoFocus($0) }))
                PanelSlider(title: "Focus", value: Binding(get: { engine.focusPosition }, set: { engine.setFocus($0) }),
                            range: 0...1, text: "\(Int((engine.focusPosition * 100).rounded()))")
            } else {
                Text("This lens has fixed focus.").font(.footnote)
            }
        }
    }
}

// MARK: - Shared pieces

struct ChipRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack {
            Text(title).frame(width: 64, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { content() }
            }
        }
        .font(.footnote)
        .padding(.horizontal, 16)
    }
}

struct ChipButton: View {
    let text: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(text, action: action)
            .foregroundStyle(isOn ? Color.yellow : Color.white)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Color.white.opacity(0.12), in: Capsule())
    }
}

struct AutoToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Auto", isOn: $isOn)
            .font(.footnote)
            .tint(.yellow)
            .padding(.horizontal, 16)
    }
}

struct PanelSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let text: String

    var body: some View {
        HStack {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: $value, in: range).tint(.yellow)
            Text(text).monospacedDigit().frame(width: 52, alignment: .trailing)
        }
        .font(.footnote)
        .padding(.horizontal, 16)
    }
}
