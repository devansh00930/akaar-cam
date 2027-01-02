import Foundation

// A photo that takes 20 minutes, a guess that is far too fast, and new photos in between.
var progress = SteadyProgress(), last: Int64 = 0, ok = true
for second in 0..<1200 {
    let photos = 1.0 + Double(second / 300)
    let now = progress.move(to: 0.97 * (1 - exp(-Double(second) / 4)) / photos)
    if now <= last || now >= SteadyProgress.total { ok = false; print("error: PROGRESS second", second, last, now) }
    last = now
}
print("PROGRESS after 20 minutes", last, ok ? "TEST OK" : "FAILED")
