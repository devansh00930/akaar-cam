import SwiftUI
import UIKit

@main
struct AkaarCamApp: App {
    @StateObject private var engine = CameraEngine()
    @Environment(\.scenePhase) private var scenePhase

    init() { Diagnostics.shared.start() }

    var body: some Scene {
        WindowGroup {
            CameraScreen(engine: engine, luts: engine.luts)
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                Diagnostics.shared.setOpen(true)
                engine.start()
            case .background:
                Diagnostics.shared.setOpen(false)
                engine.stop()
            default:
                break
            }
        }
    }
}
