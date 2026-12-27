import Foundation
import CoreGraphics

/// Carry only fractions of a count between events. Fast swipes are emitted in
/// full immediately, so the next slow movement never inherits a queued delta.
struct RelativeMotion {
    private var remainderX = 0.0
    private var remainderY = 0.0

    mutating func packets(dx: CGFloat, dy: CGFloat, speed: Double, buttons: UInt8) -> [Packet] {
        guard dx.isFinite, dy.isFinite, speed.isFinite, speed > 0 else { return [] }
        let longest = Double(max(abs(dx), abs(dy)))
        guard longest > 0 else { return [] }

        // Limit a single anomalous event to eight reports, preserving its direction.
        // Cap the multiplier before multiplication to avoid overflow on extreme input.
        let limit = 8 * 127
        let gain = min(speed, Double(limit) / longest)
        func counts(_ delta: CGFloat, remainder: inout Double) -> Int {
            let value = Double(delta) * gain + remainder
            // Ten 0.3-count movements should produce three counts, even when
            // accumulated floating-point error leaves the total just below 3.
            let nearest = value.rounded()
            let snapped = abs(value - nearest) < 1e-10 ? nearest : value
            let whole = Int(snapped)
            remainder = snapped - Double(whole)
            return min(limit, max(-limit, whole))
        }
        let x = counts(dx, remainder: &remainderX)
        let y = counts(dy, remainder: &remainderY)
        let steps = (max(abs(x), abs(y)) + 126) / 127
        guard steps > 0 else { return [] }
        if steps == 1 { return [.relative(x, y, buttons: buttons)] }

        // Difference successive points along the line, preserving both totals.
        var lastX = 0, lastY = 0
        return (1...steps).map { i in
            let nextX = Int((Double(x * i) / Double(steps)).rounded())
            let nextY = Int((Double(y * i) / Double(steps)).rounded())
            defer { lastX = nextX; lastY = nextY }
            return .relative(nextX - lastX, nextY - lastY, buttons: buttons)
        }
    }
}

/// Sides of the visible capture, named from the viewer's perspective.
enum GuardEdge: String, CaseIterable {
    case off = "关闭", all = "四边", left = "左", right = "右", top = "上", bottom = "下"
}

/// The CH9329 provides no Windows pointer coordinates. All distances here
/// are measured in the Mac preview, before relative acceleration and scaling.
struct EdgeProtection {
    let control: CGRect
    let entry: CGRect
    private let insetX: CGFloat
    private let insetY: CGFloat
    private let edge: GuardEdge

    init(frame: CGRect, edge: GuardEdge, percent: Double) {
        let amount = percent.isFinite ? min(20, max(0, percent)) / 100 : 0
        guard !frame.isEmpty, edge != .off, amount > 0 else {
            self.edge = .off
            insetX = 0
            insetY = 0
            control = frame.isEmpty ? .zero : frame
            entry = control
            return
        }
        self.edge = edge
        let x = frame.width * amount, y = frame.height * amount
        insetX = x
        insetY = y
        // AppKit coordinates increase upward. Do not apply a symmetric inset
        // when the neighboring screen only touches one side.
        func region(_ dx: CGFloat, _ dy: CGFloat) -> CGRect {
            let left = edge == .left || edge == .all ? dx : 0
            let right = edge == .right || edge == .all ? dx : 0
            let top = edge == .top || edge == .all ? dy : 0
            let bottom = edge == .bottom || edge == .all ? dy : 0
            return CGRect(x: frame.minX + left, y: frame.minY + bottom,
                          width: frame.width - left - right, height: frame.height - bottom - top)
        }
        control = region(x, y)
        // A small dead band keeps jitter from immediately recapturing the pointer.
        entry = region(x + min(8, x / 2), y + min(8, y / 2))
    }

    func attenuate(_ delta: CGVector, at point: CGPoint) -> CGVector {
        guard edge != .off else { return delta }
        func gain(_ distance: CGFloat, _ depth: CGFloat, _ side: GuardEdge) -> CGFloat {
            guard edge == .all || edge == side, depth > 0 else { return 1 }
            return min(1, max(0.18, distance / depth))
        }
        // NSEvent.deltaY is positive downward, unlike a view's local y coordinate.
        let gx = delta.dx < 0 ? gain(point.x - control.minX, insetX, .left)
                              : gain(control.maxX - point.x, insetX, .right)
        let gy = delta.dy < 0 ? gain(control.maxY - point.y, insetY, .top)
                              : gain(point.y - control.minY, insetY, .bottom)
        return CGVector(dx: delta.dx * gx, dy: delta.dy * gy)
    }
}

struct ArrowSample {
    let x: CGFloat
    let y: CGFloat
    let timestamp: TimeInterval
    init(x: CGFloat, y: CGFloat = 540, timestamp: TimeInterval) {
        self.x = x
        self.y = y
        self.timestamp = timestamp
    }
}

/// At 1080p, a right-hand extended desktop can use visual feedback instead of
/// inferring the remote left seam from the unrelated Mac pointer. Account for
/// motion still in the UART, Windows acceleration and the capture pipeline.
struct LeftSeam {
    private var sent: [(time: TimeInterval, counts: Int)] = []
    private(set) var approaching = false
    private var lastOutward: TimeInterval = 0

    mutating func limit(_ dx: CGFloat, speed: Double, sample: ArrowSample?,
                        threshold: CGFloat, now: TimeInterval) -> CGFloat? {
        guard dx < 0 else {
            if dx > 0 { approaching = false }
            return dx
        }
        guard dx.isFinite, speed.isFinite, speed > 0 else { return 0 }
        guard let sample, now - sample.timestamp < 0.24 else {
            // Unrecognized cursor: use the local border, and bound a single
            // outward flick. Do not hunt for a pointer with blind movements.
            return max(dx, -32 / speed)
        }
        let room = sample.x - threshold
        if room < 4 { return nil }
        // The measured gain was about 2.3 pixels/count on this Windows PC.
        // Reserve 3.2 pixels/count and allow for ~100 ms of feedback delay.
        sent.removeAll { sample.timestamp - $0.time > 0.10 }
        let pending = sent.reduce(0) { $0 + $1.counts }
        let budget = max(0, Int(room / 3.2) - pending)
        guard budget > 0 else { return 0 }
        let next = max(dx, -CGFloat(budget) / speed)
        sent.append((now, Int(ceil(-next * speed))))
        lastOutward = now
        approaching = true
        return next
    }

    func reached(_ sample: ArrowSample?, threshold: CGFloat, now: TimeInterval) -> Bool {
        guard approaching, now - lastOutward < 0.28, let sample,
              now - sample.timestamp < 0.15 else { return false }
        return sample.x < threshold + 4
    }
}

/// Map AppKit points into the full, untrimmed UVC image. Relative HID reports
/// are still required: absolute reports would address the primary monitor.
struct PointerFollower {
    static func target(_ p: CGPoint, frame: CGRect, video: CGSize) -> CGPoint? {
        guard !frame.isEmpty, video.width > 0, video.height > 0,
              p.x >= frame.minX, p.x <= frame.maxX, p.y >= frame.minY, p.y <= frame.maxY else { return nil }
        return CGPoint(x: ((p.x - frame.minX) / frame.width * (video.width - 1)).rounded(),
                       y: ((frame.maxY - p.y) / frame.height * (video.height - 1)).rounded())
    }

    private var aim: CGPoint?
    private var predicted: CGPoint?
    private var lastCommand = -Double.infinity
    private var lastChange = -Double.infinity
    private var lastObservation = -Double.infinity
    private var unreportedChange = false
    private struct Move {
        let time: TimeInterval
        let x: Int
        let predictedX, predictedY: CGFloat
    }
    private var pending: [Move] = []
    private var settled = false
    private let feedbackDelay = 0.075
    private var lastMove = CGVector.zero
    private var damping: CGFloat = 1
    private(set) var aligned = false

    /// A frame can show the cursor before some recent HID commands took effect.
    /// Correct only the error outside the possible range of in-flight motion.
    /// Once the last report is visible, use the measured point directly.
    private mutating func observe(_ sample: ArrowSample, goal: CGPoint) {
        guard sample.timestamp > lastObservation else { return }
        lastObservation = sample.timestamp
        let point = CGPoint(x: sample.x, y: sample.y)
        if predicted == nil || sample.timestamp - lastCommand >= feedbackDelay {
            predicted = point
            if max(abs(goal.x - point.x), abs(goal.y - point.y)) <= 1 {
                settled = true
                aligned = true
            }
            return
        }
        guard var position = predicted else { return }
        var past = position, lower = position, upper = position
        for move in pending.reversed() {
            let age = sample.timestamp - move.time
            if age >= feedbackDelay { break }
            past.x -= move.predictedX
            past.y -= move.predictedY
            if age < 0.035 {
                lower = past
                upper = past
            } else {
                lower.x = min(lower.x, past.x)
                lower.y = min(lower.y, past.y)
                upper.x = max(upper.x, past.x)
                upper.y = max(upper.y, past.y)
            }
        }
        func correction(_ seen: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let difference = seen - min(high, max(low, seen))
            return min(40, max(-40, difference * 0.7))
        }
        position.x += correction(point.x, lower.x, upper.x)
        position.y += correction(point.y, lower.y, upper.y)
        predicted = position
    }

    mutating func step(target: CGPoint, sample: ArrowSample?, now: TimeInterval, left: CGFloat) -> (Int, Int)? {
        guard target.x.isFinite, target.y.isFinite, now.isFinite, left.isFinite else { return nil }
        let goal = CGPoint(x: max(target.x, left + 2), y: target.y)
        let changed = aim != goal
        if changed {
            aim = goal
            lastChange = now
            unreportedChange = true
            damping = 1
            settled = false
            aligned = false
        }
        guard now - lastChange < 1.25, !settled, now - lastCommand >= 0.007 else { return nil }
        let seen = sample.flatMap { s -> ArrowSample? in
            guard s.timestamp <= now, now - s.timestamp < 0.105, (0..<1920).contains(s.x),
                  (0..<1080).contains(s.y) else { return nil }
            return s
        }
        pending.removeAll { (seen?.timestamp ?? now) - $0.time > feedbackDelay }
        if let seen {
            observe(seen, goal: goal)
            if settled { return nil }
            // Once the user stops at the seam, correct both axes from a
            // confirmed frame. Interleaved one-count Y reports would otherwise
            // keep X in the accelerated-swipe budget on every frame.
            if now - lastChange >= 0.025, goal.x <= left + 40, seen.x > goal.x + 1,
               seen.x < left + 140, abs(seen.y - goal.y) <= 40 {
                guard pending.isEmpty else { return nil }
                damping = 1
                lastMove = .zero
            }
        }
        guard seen != nil || unreportedChange else { return nil }
        unreportedChange = false
        guard var position = predicted else {
            // When the arrow changes shape, establish a relative baseline;
            // never send a blind repositioning burst.
            predicted = goal
            return nil
        }
        let dx = goal.x - position.x, dy = goal.y - position.y
        let distance = max(abs(dx), abs(dy))
        guard distance > 1 else { return nil }
        // On this PC, a burst of 96 counts travels about 210 pixels while an
        // isolated 3-count correction moves only two. For a fixed target,
        // damp reversals rather than oscillating on a higher-gain desktop.
        if lastCommand - lastChange > 0.030, dx * lastMove.dx + dy * lastMove.dy < 0 {
            damping = min(3, damping * 1.5)
        }
        let continuous = now - lastCommand < 0.025
        let gain = min(2.2, (continuous ? 0.68 : 0.5) + 0.132 * sqrt(distance)) * damping
        let scale = min(1 / gain, (seen == nil ? 30 : 96) / distance)
        var x = Int((dx * scale).rounded())
        let y = abs(dy) <= 1 ? 0 : Int((dy * scale).rounded())
        if x < 0 {
            // Do not spend unconfirmed rightward motion as leftward headroom.
            let room = max(0, (seen?.x ?? position.x) - left)
            let inFlight = pending.reduce(0) { $0 + max(0, -$1.x) }
            // A single slow correction with no other reports in flight has
            // a much lower peak gain than an accelerated swipe or diagonal.
            var ceiling: CGFloat = 3.2
            if pending.isEmpty, seen != nil, abs(y) <= 3 {
                if room < 19 { ceiling = 1.75 }
                else if room < 35 { ceiling = 2.1 }
                else if room < 50 { ceiling = 2.5 }
            }
            let budget = max(0, Int(room / ceiling) - inFlight)
            x = max(x, -budget)
        }
        guard x != 0 || y != 0 else { return nil }
        lastCommand = now
        lastMove = CGVector(dx: x, dy: y)
        let before = position
        position.x = max(left, min(1919, position.x + CGFloat(x) * gain))
        position.y = max(0, min(1079, position.y + CGFloat(y) * gain))
        pending.append(Move(time: now, x: x, predictedX: position.x - before.x, predictedY: position.y - before.y))
        predicted = position
        return (x, y)
    }
}
