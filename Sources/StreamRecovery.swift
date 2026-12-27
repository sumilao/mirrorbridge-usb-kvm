import Foundation

/// Driven by the main-thread watchdog and the capture queue's 1 Hz frame reports.
/// Starting a new session keeps the retry count, even across a USB reconnect.
struct StreamRecovery {
    enum Action: Equatable {
        case none, startupTimeout, stalled, reopen(attempt: Int), exhausted
    }

    private enum Phase {
        case idle, starting(TimeInterval), live(last: TimeInterval, since: TimeInterval)
        case stalled(TimeInterval), exhausted
    }

    private static let gap: TimeInterval = 2
    private static let delays: [TimeInterval] = [1.5, 3]
    private var phase = Phase.idle
    private var attempts = 0

    var exhausted: Bool {
        if case .exhausted = phase { return true }
        return false
    }

    mutating func begin(at now: TimeInterval) {
        guard !exhausted else { return }
        phase = .starting(now)
    }

    mutating func frame(at now: TimeInterval) {
        switch phase {
        case .starting, .stalled:
            phase = .live(last: now, since: now)
        case .live(let last, let since):
            // A timer tick can be missed while the main thread is busy. Only
            // consecutive frame reports count towards restoring the budget.
            let healthySince = now - last > Self.gap ? now : since
            if now - healthySince >= 15 { attempts = 0 }
            phase = .live(last: now, since: healthySince)
        case .idle, .exhausted:
            break
        }
    }

    mutating func poll(at now: TimeInterval) -> Action {
        switch phase {
        case .starting(let start) where now - start > 5:
            phase = .idle
            return .startupTimeout
        case .live(let last, _) where now - last > Self.gap:
            // Always allow another tick after detecting a gap, even on wake.
            phase = .stalled(now)
            return .stalled
        case .stalled(let start):
            guard attempts < Self.delays.count else {
                guard now - start >= Self.gap else { return .none }
                phase = .exhausted
                return .exhausted
            }
            guard now - start >= Self.delays[attempts] else { return .none }
            attempts += 1
            phase = .idle
            return .reopen(attempt: attempts)
        default:
            return .none
        }
    }
}
