import PhotosUI
import SwiftUI

/// Repairs what the lens does wrong, before log and LUT.
struct FixPanel: View {
    @ObservedObject var engine: CameraEngine
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Toggle("Spot Fix", isOn: Binding(get: { engine.spotFix }, set: { engine.setSpotFix($0) }))
                    .labelsHidden()
                    .tint(.yellow)
                    .scaleEffect(0.85)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Spot Fix").fontWeight(.semibold)
                    Text(engine.spotText).font(.caption).foregroundStyle(.white.opacity(0.7))
                }
                Spacer(minLength: 0)
                Button("Calibrate") { engine.openCalibration() }
                    .fontWeight(.semibold)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Color.yellow, in: Capsule())
                    .disabled(engine.lens == .front || !engine.isReady)
                    .opacity(engine.lens == .front ? 0.3 : 1)
            }
            .font(.footnote)
            .padding(.horizontal, 16)
            .disabled(engine.isRecording)

            PanelSlider(title: "Dehaze", value: Binding(get: { engine.dehaze }, set: { engine.setDehaze($0 < 0.03 ? 0 : $0) }),
                        range: 0...1, text: "\(Int((engine.dehaze * 100).rounded()))")

            if hasAI { aiRow }
            if !engine.usesAI { enhanceRow }

            if engine.mode != .photo, engine.stabilization, !engine.stabilizes {
                Text("Stabilization is off on this lens while Spot Fix is on.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .foregroundStyle(.white)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            engine.enhanceOld(items)
        }
    }

    /// The AI does not work on log photos and ProRAW.
    private var hasAI: Bool { engine.mode == .photo && engine.ai != nil && !engine.usesPhotoRaw && !engine.usesPhotoLog }

    private var aiRow: some View {
        HStack(spacing: 10) {
            Toggle("AI Enhance", isOn: Binding(get: { engine.aiEnhance }, set: { engine.setAIEnhance($0) }))
                .labelsHidden()
                .tint(.yellow)
                .scaleEffect(0.85)
            VStack(alignment: .leading, spacing: 2) {
                Text("AI Enhance").fontWeight(.semibold)
                Text("Detail, colour, haze, noise. 48 MP").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer(minLength: 0)
            PhotosPicker(selection: $picked, maxSelectionCount: 10, matching: .images, preferredItemEncoding: .current) {
                Text("Old photo")
                    .fontWeight(.semibold)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Color.yellow, in: Capsule())
            }
        }
        .font(.footnote)
        .padding(.horizontal, 16)
    }

    private var enhanceRow: some View {
        HStack(spacing: 10) {
            Toggle("Enhance", isOn: Binding(get: { engine.enhance }, set: { engine.setEnhance($0) }))
                .labelsHidden()
                .tint(.yellow)
                .scaleEffect(0.85)
            VStack(alignment: .leading, spacing: 2) {
                Text("Enhance").fontWeight(.semibold)
                Text(engine.enhanceText).font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer(minLength: 0)
        }
        .font(.footnote)
        .padding(.horizontal, 16)
        .disabled(engine.isRecording)
    }
}

/// Point at a wall, wait, save. Lies over the camera screen.
struct CalibrationView: View {
    @ObservedObject var engine: CameraEngine

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                HStack {
                    Button("Close") { engine.closeCalibration() }
                    Spacer()
                    Text("Calibrate").fontWeight(.semibold)
                    Spacer()
                    Button("Close") {}.hidden()
                }
                .padding(.horizontal, 18)
                .frame(height: 44)

                ZStack {
                    PreviewView(engine: engine) { _, _ in }.allowsHitTesting(false)
                    if case .found(let map) = engine.calibration { SpotCircles(spots: map.spots) }
                    if !engine.isReady { ProgressView() }
                }
                .aspectRatio(3.0 / 4.0, contentMode: .fit)

                HStack(spacing: 10) {
                    ForEach(engine.backLenses.filter { Lens.calibrated.contains($0) }) { lens in
                        Button { engine.setLensForCalibration(lens) } label: {
                            HStack(spacing: 5) {
                                Text(lens.rawValue)
                                if engine.spotMaps[lens] != nil { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) }
                            }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(engine.lens == lens ? Color.black : Color.white)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(engine.lens == lens ? Color.yellow : Color.white.opacity(0.16), in: Capsule())
                        }
                    }
                }
                .disabled(isBusy)

                VStack(spacing: 14) { step }
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
        }
    }

    private var isBusy: Bool {
        switch engine.calibration {
        case .measuring, .working: return true
        default: return !engine.isReady
        }
    }

    @ViewBuilder private var step: some View {
        switch engine.calibration {
        case .off:
            EmptyView()
        case .aim:
            text("Fill the whole frame with a plain white wall or clear sky. Then move the phone slowly in small circles.")
            action("Start") { engine.startMeasuring() }.disabled(!engine.isReady)
        case .measuring(let part):
            text("Keep moving slowly in small circles.")
            ProgressView(value: part).tint(.yellow)
        case .working:
            text("Looking for spots.")
            ProgressView()
        case .found(let map):
            text(result(map))
            HStack(spacing: 12) {
                action("Try again", isMain: false) { engine.startMeasuring() }
                action("Save") { engine.saveCalibration(map) }
            }
        case .failed(let reason):
            text(reason)
            action("Try again") { engine.startMeasuring() }
        }
    }

    private func result(_ map: SpotMap) -> String {
        guard let worst = map.spots.max(by: { $0.depth < $1.depth }) else {
            return "No spots found. This lens is clean."
        }
        let count = map.spots.count
        return String(format: "%d spot%@ found. The darkest is %.1f%% darker, after the fix %.1f%%.",
                      count, count == 1 ? "" : "s", worst.depth * 100, worst.left * 100)
    }

    private func text(_ value: String) -> some View {
        Text(value).font(.subheadline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private func action(_ title: String, isMain: Bool = true, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run)
            .fontWeight(.semibold)
            .foregroundStyle(isMain ? Color.black : Color.white)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(isMain ? Color.yellow : Color.white.opacity(0.16), in: Capsule())
    }
}

/// Marks the spots on the upright picture. The map itself is made for the sensor, which lies on its side.
struct SpotCircles: View {
    let spots: [LensSpot]

    var body: some View {
        GeometryReader { proxy in
            ForEach(spots.indices, id: \.self) { index in
                let spot = spots[index]
                let size = max(34, CGFloat(spot.size) * proxy.size.height * 1.8)
                Circle()
                    .stroke(Color.yellow, lineWidth: 2)
                    .frame(width: size, height: size)
                    .position(x: (1 - CGFloat(spot.y)) * proxy.size.width, y: CGFloat(spot.x) * proxy.size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
