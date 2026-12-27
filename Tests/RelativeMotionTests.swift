import CoreGraphics

@main
enum RelativeMotionTests {
    static func main() {
        var motion = RelativeMotion()
        func move(_ x: CGFloat, _ y: CGFloat, speed: Double = 1) -> [Packet] {
            motion.packets(dx: x, dy: y, speed: speed, buttons: 3)
        }
        precondition(move(0.5, -0.5).isEmpty)
        precondition(move(0.5, -0.5) == [.relative(1, -1, buttons: 3)])
        let small = (0..<10).flatMap { _ in move(-1, 1, speed: 0.3) }
        precondition(small == Array(repeating: .relative(-1, 1, buttons: 3), count: 3))
        precondition(move(0.9, -0.8).isEmpty && move(-0.9, 0.8).isEmpty)

        func check(_ packets: [Packet], x: Int, y: Int) {
            let count = (max(abs(x), abs(y)) + 126) / 127
            precondition(packets.count == count && count <= 8)
            var sx = 0, sy = 0
            for (i, packet) in packets.enumerated() {
                let dx = Int(Int8(bitPattern: packet.payload[2]))
                let dy = Int(Int8(bitPattern: packet.payload[3]))
                precondition(abs(dx) <= 127 && abs(dy) <= 127)
                precondition(packet == .relative(dx, dy, buttons: 3))
                sx += dx
                sy += dy
                // Half a count of rounding error per axis at each intermediate step.
                precondition(abs(sx * count - x * (i + 1)) * 2 <= count)
                precondition(abs(sy * count - y * (i + 1)) * 2 <= count)
            }
            precondition(sx == x && sy == y)
        }

        for x in -1016...1016 {
            let y = -x * 5 / 7
            check(move(CGFloat(x), CGFloat(y)), x: x, y: y)
        }
        check(move(40, -183, speed: 4), x: 160, y: -732)
        precondition(move(0, 0).isEmpty)
        check(move(.greatestFiniteMagnitude, -.greatestFiniteMagnitude / 2, speed: 4),
              x: 1016, y: -508)
        check(move(0, -1, speed: .greatestFiniteMagnitude), x: 0, y: -1016)
        precondition(move(.nan, 5).isEmpty && move(2, .infinity).isEmpty)
        for speed in [Double.nan, .infinity, -.infinity, -1, 0] {
            precondition(move(5, 6, speed: speed).isEmpty)
        }
        precondition(move(-1, 2) == [.relative(-1, 2, buttons: 3)])
        checkEdges()
        checkLeftSeam()
        checkFollower()
        checkMovingTarget()
        print("Relative motion tests passed")
    }

    private static func checkFollower() {
        let frame = CGRect(x: 40, y: 70, width: 960, height: 540)
        let video = CGSize(width: 1920, height: 1080)
        func target(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
            PointerFollower.target(CGPoint(x: x, y: y), frame: frame, video: video)
        }
        let topLeft = target(40, 609.999)!
        let bottomRight = target(999.999, 70)!
        precondition(topLeft.x == 0 && abs(topLeft.y) < 0.01)
        precondition(abs(bottomRight.x - 1919) < 0.01 && bottomRight.y == 1079)
        precondition(target(39, 300) == nil && target(500, 611) == nil)

        let goal = CGPoint(x: 640, y: 765)
        let left: CGFloat = 64
        var follower = PointerFollower()
        for tick in 0..<20 {
            let step = follower.step(target: goal, sample: nil, now: 1 + Double(tick) / 100, left: left)
            precondition((step ?? (0, 0)) == (0, 0))
        }
        let aligned = ArrowSample(x: goal.x, y: goal.y, timestamp: 2)
        precondition((follower.step(target: goal, sample: aligned, now: 2, left: left) ?? (0, 0)) == (0, 0))
        follower = PointerFollower()
        let atEdge = ArrowSample(x: left, y: 300, timestamp: 3)
        let blocked = follower.step(target: CGPoint(x: 0, y: 300), sample: atEdge, now: 3, left: left)
        precondition((blocked?.0 ?? 0) >= 0)

        // Regression from the real left-edge probe. A 57-count diagonal
        // at x=129 could put the arrow outside the captured screen.
        follower = PointerFollower()
        let nearLeft = ArrowSample(x: 129, y: 531, timestamp: 4)
        var leftCounts = 0
        for tick in 0..<8 {
            if let (x, _) = follower.step(target: CGPoint(x: 5, y: 540), sample: nearLeft,
                                         now: 4 + Double(tick) / 100, left: 1.92) {
                leftCounts += max(0, -x)
            }
        }
        precondition((1...39).contains(leftCounts))

        // While the last short diagonal to the left is in flight, don't
        // insert vertical micro-adjustments based on a partially moved frame.
        follower = PointerFollower()
        let seamGoal = CGPoint(x: 5, y: 540)
        let begin = ArrowSample(x: 33, y: 533, timestamp: 5)
        let first = follower.step(target: seamGoal, sample: begin, now: 5, left: 1.92)!
        precondition(first.0 < 0 && first.1 > 0)
        let partial = ArrowSample(x: 24, y: 534, timestamp: 5.045)
        precondition(follower.step(target: seamGoal, sample: partial, now: 5.05, left: 1.92) == nil)
        let confirmed = ArrowSample(x: 22, y: 537, timestamp: 5.09)
        let next = follower.step(target: seamGoal, sample: confirmed, now: 5.095, left: 1.92)!
        precondition(next.0 < 0 && next.1 > 0)

        // Each new frame shows where Windows was five 10 ms ticks ago.
        follower = PointerFollower()
        var cursor = CGPoint(x: 1540, y: 170)
        var delayed = Array(repeating: cursor, count: 5)
        for tick in 0..<200 {
            let now = 10 + Double(tick) / 100
            let seen = delayed.removeFirst()
            let sample = ArrowSample(x: seen.x, y: seen.y, timestamp: now)
            if let (dx, dy) = follower.step(target: goal, sample: sample, now: now, left: left) {
                precondition((-127...127).contains(dx) && (-127...127).contains(dy))
                cursor.x += CGFloat(dx) * 1.8
                cursor.y += CGFloat(dy) * 1.8
                precondition(cursor.x >= left)
            }
            delayed.append(cursor)
        }
        precondition(abs(cursor.x - goal.x) <= 3 && abs(cursor.y - goal.y) <= 3)

        // An event inside the 7 ms packet interval still needs to be sent
        // on the next timer tick, even when the arrow has changed shape.
        follower = PointerFollower()
        let start = CGPoint(x: 800, y: 500)
        let one = CGPoint(x: 810, y: 500)
        let two = CGPoint(x: 820, y: 500)
        precondition(follower.step(target: start, sample: nil, now: 10, left: left) == nil)
        precondition(follower.step(target: one, sample: nil, now: 10.010, left: left) != nil)
        precondition(follower.step(target: two, sample: nil, now: 10.013, left: left) == nil)
        precondition(follower.step(target: two, sample: nil, now: 10.021, left: left) != nil)
        precondition(follower.step(target: two, sample: nil, now: 10.100, left: left) == nil)
    }

    private static func checkMovingTarget() {
        // Move diagonally, then reverse. The sensor updates every 30 ms and
        // lags by 50 ms. Error must stay bounded *before* the target stops.
        var follower = PointerFollower()
        var cursor = CGPoint(x: 860, y: 540)
        var delay = Array(repeating: cursor, count: 5)
        var sample: ArrowSample?
        for tick in 0...240 {
            let now = 10 + Double(tick) / 100
            let seen = delay.removeFirst()
            if tick % 3 == 0 {
                sample = ArrowSample(x: seen.x.rounded(), y: seen.y.rounded(), timestamp: now)
            }
            let out = CGFloat(min(50, tick))
            let back = CGFloat(max(0, min(tick - 50, 50)))
            let goal = CGPoint(x: 860 + 8*out - 15*back, y: 540 + 3*out - 6*back)
            if let (x,y) = follower.step(target: goal, sample: sample, now: now, left: 1.92) {
                cursor.x += CGFloat(x) * 1.4
                cursor.y += CGFloat(y) * 1.4
            }
            delay.append(cursor)
            let error = max(abs(goal.x - cursor.x), abs(goal.y - cursor.y))
            precondition(error < 55)
            if tick == 240 { precondition(error <= 3) }
        }
    }

    private static func checkLeftSeam() {
        let edge: CGFloat = 64
        let start = ArrowSample(x: 96, timestamp: 10)
        var seam = LeftSeam()

        // 32 pixels of space allow 10 counts. At 2x, a 1.25-point move
        // reserves three counts, leaving at most 3.5 more points.
        precondition(seam.limit(-1.25, speed: 2, sample: start, threshold: edge, now: 10) == -1.25)
        precondition(seam.limit(-99, speed: 2, sample: start, threshold: edge, now: 10.01) == -3.5)
        precondition(seam.limit(-1, speed: 2, sample: start, threshold: edge, now: 10.18) == 0)
        // Only a newer capture can retire the pending moves.
        let fresh = ArrowSample(x: 96, timestamp: 10.18)
        precondition(seam.limit(-99, speed: 2, sample: fresh, threshold: edge, now: 10.19) == -5)

        let near = ArrowSample(x: 67, timestamp: 10.2)
        precondition(seam.reached(near, threshold: edge, now: 10.21))
        precondition(!seam.reached(fresh, threshold: edge, now: 10.21))
        precondition(!seam.reached(near, threshold: edge, now: 10.37)) // stale frame
        let later = ArrowSample(x: 67, timestamp: 10.5)
        precondition(!seam.reached(later, threshold: edge, now: 10.51)) // old movement
        precondition(seam.limit(-1, speed: 2, sample: later, threshold: edge, now: 10.51) == nil)
        precondition(seam.limit(3, speed: 2, sample: later, threshold: edge, now: 10.52) == 3)
        precondition(!seam.approaching)

        // A missing or stale cursor cannot trigger a release or an unlimited fling.
        precondition(seam.limit(-120, speed: 2, sample: nil, threshold: edge, now: 11) == -16)
        precondition(seam.limit(-120, speed: 4, sample: later, threshold: edge, now: 11) == -8)
        precondition(seam.limit(-2, speed: 1, sample: nil, threshold: edge, now: 11) == -2)
        precondition(!seam.reached(nil, threshold: edge, now: 11))
    }

    private static func checkEdges() {
        // Nonzero origin and different dimensions catch flipped axes and incorrect percentages.
        let frame = CGRect(x: 40, y: 70, width: 1000, height: 500)
        let cases: [(GuardEdge, Double, CGRect)] = [
            (.off, 8, frame), (.all, 0, frame),
            (.left, 8, CGRect(x: 120, y: 70, width: 920, height: 500)),
            (.right, 8, CGRect(x: 40, y: 70, width: 920, height: 500)),
            (.top, 8, CGRect(x: 40, y: 70, width: 1000, height: 460)),
            (.bottom, 8, CGRect(x: 40, y: 110, width: 1000, height: 460)),
            (.all, 8, CGRect(x: 120, y: 110, width: 840, height: 420))
        ]
        for (edge, percent, rect) in cases {
            let protection = EdgeProtection(frame: frame, edge: edge, percent: percent)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            precondition(protection.control == rect && rect.contains(protection.entry))
            precondition(protection.entry.contains(center))
            if edge == .off || percent == 0 { precondition(protection.entry == frame) }

            // AppKit positions grow upwards, but positive mouse deltaY points down.
            let samples: [(GuardEdge, CGPoint, CGVector)] = [
                (.left, CGPoint(x: rect.minX + 0.5, y: rect.midY), CGVector(dx: -10, dy: 3)),
                (.right, CGPoint(x: rect.maxX - 0.5, y: rect.midY), CGVector(dx: 10, dy: 3)),
                (.top, CGPoint(x: rect.midX, y: rect.maxY - 0.5), CGVector(dx: 3, dy: -10)),
                (.bottom, CGPoint(x: rect.midX, y: rect.minY + 0.5), CGVector(dx: 3, dy: 10))
            ]
            for (side, point, outward) in samples {
                let guarded = percent > 0 && (edge == .all || edge == side)
                precondition(protection.control.contains(point))
                precondition(protection.entry.contains(point) == !guarded)
                precondition(protection.attenuate(outward, at: center) == outward)
                let inward = CGVector(dx: -outward.dx, dy: -outward.dy)
                precondition(protection.attenuate(inward, at: point) == inward)
                let result = protection.attenuate(outward, at: point)
                if !guarded {
                    precondition(result == outward)
                } else if side == .left || side == .right {
                    precondition((0..<1).contains(result.dx / outward.dx) && result.dy == outward.dy)
                } else {
                    precondition((0..<1).contains(result.dy / outward.dy) && result.dx == outward.dx)
                }
            }
        }
    }
}
