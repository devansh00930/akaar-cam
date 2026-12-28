import SwiftUI
import UIKit

@main
struct AkaarCamApp: App {
    @StateObject private var engine = CameraEngine()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            CameraScreen(engine: engine, luts: engine.luts)
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                engine.start()
            case .background:
                engine.stop()
            default:
                break
            }
        }
    }
}
