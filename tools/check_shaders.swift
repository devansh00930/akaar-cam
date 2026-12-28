// Compiles the shader file on the build machine, so mistakes show up before the app is installed.
import Foundation
import Metal

let source = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
guard let device = MTLCreateSystemDefaultDevice() ?? MTLCopyAllDevices().first else {
    print("No GPU on this machine, shader check skipped.")
    exit(0)
}
do {
    let library = try device.makeLibrary(source: source, options: nil)
    let missing = ["recordFrame", "recordLog", "recordNormal", "developRaw", "shrinkLog", "previewVertex", "previewFragment", "previewLogFragment", "previewNormalFragment"].filter { !library.functionNames.contains($0) }
    if !missing.isEmpty {
        print("error: missing shader functions \(missing)")
        exit(1)
    }
    print("Shaders OK")
} catch {
    print("error: shaders did not compile: \(error)")
    exit(1)
}
