import Foundation

@main
enum StreamRecoveryTests {
    static func main() {
        startup()
        shortPause()
        repeatedStalls()
        continuousFrames()
        missedTimer()
        print("Stream recovery tests passed")
    }

    private static func startup() {
        var recovery = StreamRecovery()
        precondition(recovery.poll(at: 20) == .none)
        recovery.begin(at: 21)
        precondition(recovery.poll(at: 26) == .none)
        precondition(recovery.poll(at: 26.5) == .startupTimeout)
        precondition(recovery.poll(at: 40) == .none)
    }

    private static func shortPause() {
        var recovery = StreamRecovery()
        recovery.begin(at: 0)
        recovery.frame(at: 1)
        precondition(recovery.poll(at: 3) == .none)
        // The first wake/timer event observes the gap, even if delayed.
        precondition(recovery.poll(at: 20) == .stalled)
        precondition(recovery.poll(at: 20) == .none)
        precondition(recovery.poll(at: 21) == .none)
        recovery.frame(at: 21.25)
        precondition(recovery.poll(at: 21.5) == .none)
        precondition(recovery.poll(at: 24) == .stalled)
        precondition(recovery.poll(at: 25.5) == .reopen(attempt: 1))
        precondition(recovery.poll(at: 30) == .none)
    }

    private static func afterOneReopen() -> StreamRecovery {
        var recovery = StreamRecovery()
        recovery.begin(at: 0)
        recovery.frame(at: 1)
        precondition(recovery.poll(at: 3.5) == .stalled)
        precondition(recovery.poll(at: 5) == .reopen(attempt: 1))
        recovery.begin(at: 5)
        return recovery
    }

    private static func repeatedStalls() {
        var recovery = afterOneReopen()
        // A startup timeout followed by the existing safe-format fallback
        // cannot restore the budget, nor can a single good frame.
        precondition(recovery.poll(at: 11) == .startupTimeout)
        recovery.begin(at: 12)
        recovery.frame(at: 13)
        precondition(recovery.poll(at: 15.5) == .stalled)
        precondition(recovery.poll(at: 18) == .none)
        precondition(recovery.poll(at: 18.5) == .reopen(attempt: 2))
        recovery.begin(at: 18.5)
        recovery.frame(at: 19)
        precondition(recovery.poll(at: 22) == .stalled)
        precondition(recovery.poll(at: 23) == .none)
        precondition(recovery.poll(at: 24) == .exhausted)
        precondition(recovery.exhausted)
        // Unrelated device discovery and stale callbacks cannot rearm retries.
        recovery.begin(at: 25)
        recovery.frame(at: 26)
        precondition(recovery.poll(at: 40) == .none)
        precondition(recovery.exhausted)
    }

    private static func continuousFrames() {
        var recovery = afterOneReopen()
        for second in 6...21 {
            recovery.frame(at: Double(second))
            precondition(recovery.poll(at: Double(second) + 0.5) == .none)
        }
        precondition(recovery.poll(at: 24) == .stalled)
        precondition(recovery.poll(at: 25.5) == .reopen(attempt: 1))
    }

    private static func missedTimer() {
        var recovery = afterOneReopen()
        for second in 6...20 { recovery.frame(at: Double(second)) }
        // Missing a timer tick must not turn two disjoint periods into
        // fifteen seconds of uninterrupted video.
        recovery.frame(at: 24)
        precondition(recovery.poll(at: 27) == .stalled)
        precondition(recovery.poll(at: 28.5) == .none)
        precondition(recovery.poll(at: 30) == .reopen(attempt: 2))
    }
}
