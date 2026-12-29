import Foundation
import MetricKit

struct CameraException: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// Runs camera code that can throw Objective-C exceptions, which would close the app.
func guarded<T>(_ work: () throws -> T) throws -> T {
    var result: Result<T, Error>?
    let exception = AKCatch { result = Result { try work() } }
    if let exception {
        let reason = exception.reason ?? exception.name.rawValue
        Diagnostics.shared.note("exception: \(reason)")
        throw CameraException(reason: reason)
    }
    guard let result else { throw CameraException(reason: "The camera did not answer.") }
    return try result.get()
}

/// A small text file with what the camera did last, and crash reports from iOS. Nothing leaves the phone by itself.
final class Diagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = Diagnostics()

    private let queue = DispatchQueue(label: "akaar.log")
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Reports", isDirectory: true)
    private var log: URL { folder.appendingPathComponent("log.txt") }

    /// The app was closed by a crash last time.
    private(set) var crashedLastTime = false

    func start() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? Int, size > 200_000 {
            try? FileManager.default.removeItem(at: log)
        }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        // An update also closes the app, so only the same build counts.
        crashedLastTime = UserDefaults.standard.string(forKey: "openBuild") == build
        setOpen(false)
        NSSetUncaughtExceptionHandler { exception in
            Diagnostics.shared.write("uncaught: \(exception.reason ?? exception.name.rawValue)\n"
                + exception.callStackSymbols.prefix(20).joined(separator: "\n"))
        }
        MXMetricManager.shared.add(self)
        note("start, build \(build), \(ProcessInfo.processInfo.operatingSystemVersionString)"
             + (crashedLastTime ? ", last time it closed unexpectedly" : ""))
    }

    func setOpen(_ value: Bool) {
        UserDefaults.standard.set(value ? Bundle.main.infoDictionary?["CFBundleVersion"] as? String : nil, forKey: "openBuild")
    }

    func note(_ text: String) {
        queue.async { self.write(text) }
    }

    private func write(_ text: String) {
        let time = Date().formatted(date: .numeric, time: .standard)
        let data = Data("\(time)  \(text)\n".utf8)
        if let file = try? FileHandle(forWritingTo: log) {
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: data)
            try? file.close()
        } else {
            try? data.write(to: log)
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads where !(payload.crashDiagnostics ?? []).isEmpty || !(payload.hangDiagnostics ?? []).isEmpty {
            let name = "crash-\(Int(payload.timeStampEnd.timeIntervalSince1970)).json"
            try? payload.jsonRepresentation().write(to: folder.appendingPathComponent(name))
        }
    }

    /// The files to send when something goes wrong.
    var files: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }
}
