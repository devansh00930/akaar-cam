import Foundation
import Metal
import Photos
import UIKit
import os

/// Finishes photos one after another, while the camera is already free for the next one.
/// Every photo is stored first, so none is lost when the app is closed.
final class AIQueue: ObservableObject {
    @Published private(set) var waiting = 0
    @Published private(set) var note: String?

    /// Called with the saved photo and its small picture.
    var didSave: ((String, CGImage?) -> Void)?
    /// True while something more important runs, like a recording.
    var isHeld: () -> Bool = { false }
    var spotGain: ((String) -> MTLTexture?)?

    /// The look for leaves and flowers, nil = off.
    var plantLook: LUTTable? {
        get { lock.lock(); defer { lock.unlock() }; return green }
        set { lock.lock(); green = newValue; lock.unlock() }
    }
    private var green: LUTTable?            // lock

    private struct Ticket: Codable {
        var lens: String?
        var scale: [Float] = [1, 1]
        var spot: Float = 0
        var dehaze: Float = 0
        var effects: [Float] = [0, 0, 0]
        var stop: Float?            // optional: photos stored by an older version do not have it
        var focus: [Float]?
        var adapts: Bool?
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
    private var background = UIBackgroundTaskIdentifier.invalid     // main, about 30 seconds after closing
    private var long: AKLongWork?                                   // main, as long as needed, iOS 26 and later
    private var longName: String?                                   // main, asked for or running
    private var finishedInLong = 0
    private var lastProgress = Date.distantPast
    private var photoStart = Date()                                 // main
    private var photoPart = 0.0                                     // main, never goes back
    private var pulse: Timer?                                       // main
    private var usual = 12.0                                        // main, seconds for a photo, learned from the last ones
    private var usualClosed = 60.0                                  // the same for a closed app, where the graphics chip is not allowed
    private var steady = SteadyProgress()                           // main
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

    @objc private func closed() {
        // Without any time from iOS the photo waits until the app is open again.
        if long == nil, background == .invalid { setPaused(true) }
        Diagnostics.shared.note("closed with \(jobs.count) AI photos, long time: \(long != nil), short time: \(background != .invalid)")
    }

    // MARK: Time after closing

    private func askForTime() {
        if background == .invalid {
            background = UIApplication.shared.beginBackgroundTask(withName: "AI photo") { [weak self] in self?.shortTimeEnded() }
        }
        guard longName == nil, AKLongWork.isAvailable, UIApplication.shared.applicationState != .background,
              let bundle = Bundle.main.bundleIdentifier else { return }
        let name = "\(bundle).ai.\(UUID().uuidString)"
        longName = name
        finishedInLong = 0
        steady = SteadyProgress()
        let problem = AKLongWork.start(withIdentifier: name, title: "AI Enhance", subtitle: subtitle, began: { [weak self] work in
            guard let self, longName == name, !jobs.isEmpty else { return work.finish(true) }
            long = work
            setPaused(false)
            report(0)
            self.work()
        }, expired: { [weak self] work in
            // The photo itself is safe, so this is no failure. iOS may still write one below it.
            work.setTitle("Photo is safe", subtitle: "Open Akaar Cam to finish it")
            work.finish(true)
            guard let self, longName == name else { return }
            long = nil
            longName = nil
            Diagnostics.shared.note(String(format: "iOS ended the long time, %.0f s into a photo, %.0f %% done, %d MB free", Date().timeIntervalSince(photoStart),
                                           photoPart * 100, Int(os_proc_available_memory() / 1_000_000)))
            if UIApplication.shared.applicationState == .background, background == .invalid { setPaused(true) }
        })
        if let problem {
            longName = nil
            Diagnostics.shared.note("no long time: \(problem), \(name)")
        }
    }

    private func shortTimeEnded() {
        if long == nil { setPaused(true) }
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private func giveBackTime() {
        if let long {
            long.setDone(SteadyProgress.total, of: SteadyProgress.total)
            long.finish(true)
        } else if let longName {
            AKLongWork.cancel(longName)
        }
        long = nil
        longName = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }

    private var isClosed: Bool { UIApplication.shared.applicationState == .background }

    private var subtitle: String { jobs.count <= 1 ? "Finishing your photo" : "\(jobs.count) photos left" }

    /// 0...1 of the photo in work
    private func report(_ part: Double) {
        photoPart = max(photoPart, min(part, 1))
        guard let long else { return }
        long.setDone(steady.move(to: (Double(finishedInLong) + photoPart) / Double(finishedInLong + max(jobs.count, 1))), of: SteadyProgress.total)
        long.setTitle("AI Enhance", subtitle: subtitle)
    }

    /// iOS stops a task that reports nothing for a while, and looking, blur and saving have no steps of their own.
    /// So the time also counts: after the usual time of a photo about two thirds are done.
    private func startPulse() {
        guard pulse == nil else { return }
        pulse = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, isWorking else {
                timer.invalidate()
                self?.pulse = nil
                return
            }
            report(0.97 * (1 - exp(-Date().timeIntervalSince(photoStart) / (isClosed ? usualClosed : usual))))
        }
    }

    /// Called for each tile, on the AI queue.
    private func moved(_ part: Double) {
        while isHeld(), !isPaused { Thread.sleep(forTimeInterval: 0.5) }
        guard Date().timeIntervalSince(lastProgress) > 0.5 else { return }
        lastProgress = Date()
        DispatchQueue.main.async { self.report(part) }
    }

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
                effects.stop = ticket.stop ?? 0
                effects.adapts = ticket.adapts ?? false
                if let focus = ticket.focus, focus.count == 2 { effects.focus = SIMD2(focus[0], focus[1]) }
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
                            dehaze: fix.dehaze, effects: [effects.sharpen, effects.vignette, effects.blur],
                            stop: effects.stop > 0 ? effects.stop : nil, focus: effects.focus.map { [$0.x, $0.y] }, adapts: effects.adapts ? true : nil)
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
    func fakeWork(_ count: Int = 2) { waiting = count }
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
        guard !isWorking else { return }
        guard let job = jobs.first else { return giveBackTime() }
        guard !isPaused else { return }
        isWorking = true
        photoStart = Date()
        photoPart = 0
        startPulse()
        askForTime()
        let file = folder.appendingPathComponent(job.name + ".photo")
        queue.async { [self] in
            guard let data = try? Data(contentsOf: file) else { return DispatchQueue.main.async { self.ended(job, nil, nil) } }
            // A photo that made iOS close the app three times is saved as it is, or the app would close again and again.
            let marker = folder.appendingPathComponent(job.name + ".try")
            let tries = (try? Data(contentsOf: marker))?.count ?? 0
            if tries >= 3 { return save(data, job, "AI did not work, original saved") }
            // In a closed app iOS gives less memory. Starting without enough of it would only end in a crash.
            if DispatchQueue.main.sync(execute: { UIApplication.shared.applicationState == .background }), (1..<500_000_000).contains(os_proc_available_memory()) {
                Diagnostics.shared.note("AI waits for the open app, \(os_proc_available_memory() / 1_000_000) MB free")
                setPaused(true)
                return DispatchQueue.main.async {
                    self.isWorking = false
                    self.giveBackTime()
                    if UIApplication.shared.applicationState != .background { self.opened() }
                }
            }
            try? Data(count: tries + 1).write(to: marker)
            let began = Date()
            do {
                let result = try guarded {
                    try self.finisher.finish(data, fix: job.fix, table: self.table(job.name), effects: job.effects, plantLook: self.plantLook, isPaused: { self.isPaused },
                                             progress: { self.moved($0) })
                }
                Diagnostics.shared.note(String(format: "AI %.1f s, %@: %@ | %@ | %d faces, %d text", Date().timeIntervalSince(began), self.finisher.engineName, result.summary,
                                               result.insight.labels.joined(separator: " "), result.insight.faces.count, result.insight.text.count))
                Diagnostics.shared.note("AI steps: \(result.steps)" + (job.effects.stop > 0 ? " | \(PortraitBlur.note)" : ""))
                save(result.data, job, result.summary)
            } catch AIError.paused {
                try? FileManager.default.removeItem(at: marker)
                // Goes on when the app is open again. It may already be.
                DispatchQueue.main.async {
                    self.isWorking = false
                    self.work()
                }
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
            finishedInLong += 1
            let seconds = Date().timeIntervalSince(photoStart)
            if isClosed { usualClosed = min(max(usualClosed * 0.5 + seconds * 0.5, 15), 300) } else { usual = min(max(usual * 0.5 + seconds * 0.5, 4), 90) }
        }
        waiting = jobs.count
        show(text)
        if job != nil { work() } else { giveBackTime() }
    }

    private func show(_ text: String?) {
        note = text
        noteCount += 1
        let count = noteCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if count == self.noteCount { self.note = nil } }
    }
}
