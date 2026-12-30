import Foundation
import Metal
import Photos
import UIKit

/// Finishes photos one after another, while the camera is already free for the next one.
/// Every photo is stored first, so none is lost when the app is closed.
final class AIQueue: ObservableObject {
    @Published private(set) var waiting = 0
    @Published private(set) var note: String?

    /// Called with the saved photo and its small picture.
    var didSave: ((String, CGImage?) -> Void)?
    var spotGain: ((String) -> MTLTexture?)?

    private struct Ticket: Codable {
        var lens: String?
        var scale: [Float] = [1, 1]
        var spot: Float = 0
        var dehaze: Float = 0
        var effects: [Float] = [0, 0, 0]
    }

    private struct Job {
        let name: String
        var fix: LensFix
        var effects = PhotoEffects()
        var thumbnail: CGImage?
        var tries = 0
    }

    private let finisher: AIFinisher
    private let queue = DispatchQueue(label: "akaar.ai", qos: .userInitiated)
    private var jobs: [Job] = []            // main
    private var isWorking = false           // main
    private var noteCount = 0
    private let lock = NSLock()
    private var paused = false
    private let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIQueue", isDirectory: true)

    init(finisher: AIFinisher) {
        self.finisher = finisher
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(opened), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(closed), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    private var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    private func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }

    @objc private func closed() { setPaused(true) }

    @objc private func opened() {
        setPaused(false)
        restore()
        work()
    }

    /// Photos that were not finished when the app was closed.
    private func restore() {
        let known = Set(jobs.map(\.name))
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".photo") }.sorted()
        for file in files {
            let name = String(file.dropLast(6))
            guard !known.contains(name) else { continue }
            var fix = LensFix(), effects = PhotoEffects()
            if let data = try? Data(contentsOf: folder.appendingPathComponent(name + ".json")),
               let ticket = try? JSONDecoder().decode(Ticket.self, from: data) {
                fix.dehaze = ticket.dehaze
                if ticket.effects.count == 3 {
                    effects = PhotoEffects(sharpen: ticket.effects[0], vignette: ticket.effects[1], blur: ticket.effects[2])
                }
                if let lens = ticket.lens, ticket.spot > 0, ticket.scale.count == 2, let gain = spotGain?(lens) {
                    fix.gain = gain
                    fix.uniforms.spot = ticket.spot
                    fix.uniforms.scale = SIMD2(ticket.scale[0], ticket.scale[1])
                }
            }
            jobs.append(Job(name: name, fix: fix, effects: effects))
        }
        waiting = jobs.count
    }

    /// Returns false when the photo could not be stored. The caller then saves it the normal way.
    func add(_ data: Data, fix: LensFix = LensFix(), lens: String? = nil, table: LUTTable? = nil, effects: PhotoEffects = PhotoEffects(),
             thumbnail: CGImage? = nil) -> Bool {
        let name = String(format: "%.0f-%@", Date().timeIntervalSince1970 * 1000, String(UUID().uuidString.prefix(6)))
        let ticket = Ticket(lens: lens, scale: [fix.uniforms.scale.x, fix.uniforms.scale.y], spot: fix.gain == nil ? 0 : fix.uniforms.spot,
                            dehaze: fix.dehaze, effects: [effects.sharpen, effects.vignette, effects.blur])
        do {
            // The photo comes last: without it the rest is ignored after a restart.
            if let table { try AIQueue.pack(table).write(to: folder.appendingPathComponent(name + ".lut"), options: .atomic) }
            try JSONEncoder().encode(ticket).write(to: folder.appendingPathComponent(name + ".json"), options: .atomic)
            try data.write(to: folder.appendingPathComponent(name + ".photo"), options: .atomic)
        } catch {
            remove(name)
            return false
        }
        jobs.append(Job(name: name, fix: fix, effects: effects, thumbnail: thumbnail))
        waiting = jobs.count
        work()
        return true
    }

    private func remove(_ name: String) {
        for end in [".photo", ".json", ".lut", ".try"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name + end)) }
    }

    #if targetEnvironment(simulator)
    func fakeWork() { waiting = 2 }
    #endif

    private static let lutSize = 33

    private static func pack(_ table: LUTTable) -> Data {
        let n = lutSize
        var grid: [SIMD3<Float>] = []
        for i in 0..<(n * n * n) { grid.append(SIMD3(Float(i % n), Float(i / n % n), Float(i / n / n)) / Float(n - 1)) }
        var values: [Float] = []
        for c in table.apply(to: grid) { values += [c.x, c.y, c.z] }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func table(_ name: String) -> LUTTable? {
        let n = AIQueue.lutSize
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name + ".lut")), data.count == n * n * n * 12 else { return nil }
        return .float(size: n, rgb: data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
    }

    private func work() {
        guard !isWorking, !isPaused, let job = jobs.first else { return }
        isWorking = true
        let file = folder.appendingPathComponent(job.name + ".photo")
        queue.async { [self] in
            guard let data = try? Data(contentsOf: file) else { return DispatchQueue.main.async { self.ended(job, nil, nil) } }
            // A photo that made iOS close the app twice is saved as it is, or the app would close again and again.
            let marker = folder.appendingPathComponent(job.name + ".try")
            let tries = (try? Data(contentsOf: marker))?.count ?? 0
            if tries >= 2 { return save(data, job, "AI did not work, original saved") }
            try? Data(count: tries + 1).write(to: marker)
            let began = Date()
            do {
                let result = try guarded {
                    try self.finisher.finish(data, fix: job.fix, table: self.table(job.name), effects: job.effects, isPaused: { self.isPaused })
                }
                Diagnostics.shared.note(String(format: "AI %.1f s: %@ | %@ | %d faces, %d text", Date().timeIntervalSince(began), result.summary,
                                               result.insight.labels.joined(separator: " "), result.insight.faces.count, result.insight.text.count))
                save(result.data, job, result.summary)
            } catch AIError.paused {
                try? FileManager.default.removeItem(at: marker)
                DispatchQueue.main.async { self.isWorking = false }      // goes on when the app is open again
            } catch {
                Diagnostics.shared.note("AI failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    if self.jobs.first?.name == job.name, job.tries < 1 {
                        self.jobs[0].tries += 1
                        self.isWorking = false
                        self.work()
                    } else {
                        self.queue.async { self.save(data, job, "AI did not work, original saved") }
                    }
                }
            }
        }
    }

    private func save(_ data: Data, _ job: Job, _ text: String) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                return DispatchQueue.main.async { self.ended(nil, nil, "Allow Photos access in Settings to save photos.") }
            }
            var id: String?
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
                id = request.placeholderForCreatedAsset?.localIdentifier
            }, completionHandler: { success, _ in
                DispatchQueue.main.async {
                    if success, let id { self.didSave?(id, job.thumbnail) }
                    self.ended(success ? job : nil, id, success ? text : "The photo could not be saved.")
                }
            })
        }
    }

    /// `job` is nil when the photo has to stay in the queue.
    private func ended(_ job: Job?, _ id: String?, _ text: String?) {
        isWorking = false
        if let job {
            remove(job.name)
            jobs.removeAll { $0.name == job.name }
        }
        waiting = jobs.count
        show(text)
        if job != nil { work() }
    }

    private func show(_ text: String?) {
        note = text
        noteCount += 1
        let count = noteCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if count == self.noteCount { self.note = nil } }
    }
}
