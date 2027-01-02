import Foundation

/// Progress that iOS believes. It ends long work with "Task failed" when nothing moves for about 30 seconds,
/// so this one moves with every call, never goes back (also when photos are added) and is never full too early.
struct SteadyProgress {
    static let total: Int64 = 1_000_000
    private(set) var done: Int64 = 0

    /// `part` is what is really done, 0...1.
    mutating func move(to part: Double) -> Int64 {
        let goal = Int64(min(max(part, 0), 1) * 0.98 * Double(SteadyProgress.total))
        let step = max((SteadyProgress.total - done) / 2000, 1)
        done = min(max(done + step, goal), SteadyProgress.total - 1)
        return done
    }
}
