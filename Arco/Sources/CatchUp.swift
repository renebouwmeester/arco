// A renderer that plays far behind (AR10, 24 Dec 2026): a tester's Linn ran 5 min 41 s behind the Music app (15 Nov), the KEF once a
// whole track (26 Oct) — and stayed there, as Arco only got back in step at a resume. A renderer is 5–10 s behind by itself, 19 at
// most in two months of logs (HQPlayer); what is well over that, and stays, gets a fresh start from where the player is.
//
// Only when the renderer's position really runs along with the clock: in six of the seven times the logs showed a large distance,
// the position stood still — a renderer that stopped, or doesn't say where it is. That is not being behind, and a fresh start would
// break into music that plays well.
import Foundation

struct CatchUp {
    static let limitMs = 25_000
    /// At most once in this time: a renderer that can't keep up gets no string of interruptions.
    static let rest: TimeInterval = 300

    private var last: (slice: Int, ms: Int, at: Date)?
    private var times = 0
    private var restUntil = Date.distantPast

    /// Every heartbeat, while player and renderer play: true when it is time for a fresh start — behind three times in a row, the
    /// position running along (80% of the clock at least) in between.
    mutating func isDue(slice: Int, positionMs: Int, behindMs: Int, now: Date = Date()) -> Bool {
        defer { last = (slice, positionMs, now) }
        guard behindMs > Self.limitMs else { times = 0; return false }
        guard let last else { times = 1; return false }
        // On into the next slice is running along too.
        let runs = slice > last.slice || Double(positionMs - last.ms) >= now.timeIntervalSince(last.at) * 800
        times = runs ? times + 1 : 1
        return times >= 3 && now >= restUntil
    }

    /// The fresh start was given.
    mutating func done(now: Date = Date()) { times = 0; last = nil; restUntil = now.addingTimeInterval(Self.rest) }
    /// Paused, or something else between two readings: count from the start.
    mutating func interrupted() { times = 0; last = nil }
}
