import SwiftUI

/// Lightroom-style sliders: pick a tool, move one slider.
struct EditPanel: View {
    @ObservedObject var engine: CameraEngine
    @State private var tool = EditTool.exposure

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("Reset") { engine.resetEdits() }
                    .foregroundStyle(engine.edits.isEmpty ? Color.white.opacity(0.35) : Color.yellow)
                    .disabled(engine.edits.isEmpty)
                Spacer()
                if engine.mode != .photo {
                    Text("Save in video").foregroundStyle(.white.opacity(0.8))
                    Toggle("Save in video", isOn: $engine.saveLUTInVideo)
                        .labelsHidden()
                        .tint(.yellow)
                        .scaleEffect(0.8)
                        .disabled(engine.isRecording)
                }
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(height: 28)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(EditTool.allCases) { item in toolButton(item) }
                }
                .padding(.horizontal, 12)
            }

            if tool == .blur && !engine.canBlur {
                Text("Blur works in Standard video and photos.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(height: 32)
            } else {
                PanelSlider(title: tool.rawValue, value: value, range: tool.range, text: text)
            }
        }
    }

    private var value: Binding<Float> {
        Binding(get: { engine.edits[tool] },
                set: { engine.setEdit(tool, abs($0) < 0.03 ? 0 : $0) })     // easy to get back to 0
    }

    private var text: String {
        let value = engine.edits[tool]
        if tool == .exposure { return String(format: "%+.1f", value * 2) }
        return String(format: tool.range.lowerBound < 0 ? "%+d" : "%d", Int((value * 100).rounded()))
    }

    private func toolButton(_ item: EditTool) -> some View {
        Button { tool = item } label: {
            VStack(spacing: 5) {
                Image(systemName: item.icon)
                    .font(.system(size: 18))
                    .frame(width: 44, height: 40)
                    .background(tool == item ? Color.yellow.opacity(0.2) : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                    .overlay(alignment: .topTrailing) {
                        if engine.edits[item] != 0 { Circle().fill(.yellow).frame(width: 7, height: 7).padding(4) }
                    }
                Text(item.rawValue).font(.system(size: 10)).lineLimit(1)
            }
            .frame(width: 60)
            .foregroundStyle(tool == item ? Color.yellow : Color.white)
        }
        .accessibilityAddTraits(tool == item ? .isSelected : [])
    }
}
