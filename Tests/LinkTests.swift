import Darwin
import Foundation

/// The fake adapter owns the master end of a PTY. Use independent test vectors
/// so a broken Packet encoder cannot also change the expected bytes.
private final class Adapter {
    private var master: Int32 = -1
    private var slave: Int32 = -1
    let link: SerialLink
    private let path: String
    let ready = DispatchSemaphore(value: 0)
    let silent = DispatchSemaphore(value: 0)
    let unplugged = DispatchSemaphore(value: 0)
    let failed = DispatchSemaphore(value: 0)
    let recoverable = DispatchSemaphore(value: 0)
    let ack = DispatchSemaphore(value: 0)
    private let onHelper: ([UInt8]) -> Void

    init(baud: Int, interval: TimeInterval = 2, onHelper: @escaping ([UInt8]) -> Void = { _ in }) {
        self.onHelper = onHelper
        link = SerialLink(pollInterval: interval)
        var name = [CChar](repeating: 0, count: 1024)
        precondition(openpty(&master, &slave, &name, nil, nil) == 0)
        path = String(cString: name)
        reconnect(baud: baud)
    }

    func reconnect(baud: Int, vid: Int = 0x1a86, pid: Int = 0x7523) {
        link.connect(path: path, baud: baud, vid: vid, pid: pid) { [ready, silent, unplugged, failed, recoverable, ack, onHelper] event in
            switch event {
            case .state(.ready): ready.signal()
            case .state(.silent): silent.signal()
            case .state(.disconnected): unplugged.signal()
            case .state(.error): failed.signal()
            case .transportLost: recoverable.signal()
            case .ack(3): ack.signal()
            case .helperData(let data): onHelper(data)
            default: break
            }
        }
        expect([0x57, 0xab, 0, 1, 0, 3]) // GET_INFO
    }

    func expectQuiet(_ milliseconds: Int32, line: UInt = #line) {
        var item = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        precondition(poll(&item, 1, milliseconds) == 0, "Unexpected traffic on line \(line)")
    }

    func frame(line: UInt = #line) -> [UInt8] {
        var received: [UInt8] = []
        while received.count < 5 || received.count < 6 + Int(received[4]) {
            var item = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            precondition(poll(&item, 1, 2000) > 0, "Timeout on line \(line)")
            let length = received.count < 5 ? 5 : 6 + Int(received[4])
            var chunk = [UInt8](repeating: 0, count: length - received.count)
            let count = Darwin.read(master, &chunk, chunk.count)
            precondition(count > 0, "Read failed on line \(line)")
            received += chunk.prefix(count)
        }
        return received
    }

    func expect(_ bytes: [UInt8], line: UInt = #line) {
        let received = frame(line: line)
        precondition(received == bytes, "Unexpected packet on line \(line): \(received)")
    }

    func reply(_ bytes: [UInt8]) {
        precondition(Darwin.write(master, bytes, bytes.count) == bytes.count)
    }

    func hangup() {
        Darwin.close(master)
        master = -1
    }

    deinit {
        link.stop()
        if master >= 0 { hangup() }
        Darwin.close(slave)
    }
}

@main
enum LinkTests {
    static func main() {
        let serial = PortDiscovery.Port(id: "/dev/cu.usbserial-1", vid: 0x1a86, pid: 0x7523)
        precondition(serial.wch && serial.name == "usbserial-1")
        var recovery = SerialRecovery()
        let other = PortDiscovery.Port(id: serial.id, vid: 0x1a86, pid: 0x55d3)
        recovery.schedule(port: serial, baud: 57600, now: 0)
        precondition(!recovery.take(port: other, baud: 57600, now: 3))
        precondition(!recovery.take(port: serial, baud: 57600, now: 4))
        recovery.schedule(port: serial, baud: 57600, now: 5)
        precondition(!recovery.take(port: serial, baud: 9600, now: 7))
        for time in [10.0, 20.0, 30.0] {
            recovery.schedule(port: serial, baud: 57600, now: time)
            precondition(!recovery.take(port: serial, baud: 57600, now: time + 1))
            precondition(recovery.take(port: serial, baud: 57600, now: time + 10))
            precondition(!recovery.take(port: serial, baud: 57600, now: time + 10))
        }
        recovery.schedule(port: serial, baud: 57600, now: 40)
        precondition(!recovery.take(port: serial, baud: 57600, now: 53))
        recovery.schedule(port: serial, baud: 57600, now: 101)
        precondition(recovery.take(port: serial, baud: 57600, now: 103))
        let connected: [UInt8] = [0x57, 0xab, 0, 0x81, 8, 0x38, 1, 2, 0, 0, 0, 0, 0, 0xc6]
        checkHelper(connected: connected)
        checkHelperKeyboard(connected: connected)
        checkKeyboardRecovery(connected: connected)
        checkRapidReentry(connected: connected)
        let peer = Adapter(baud: 9600)
        peer.reply(connected)
        precondition(peer.ready.wait(timeout: .now() + 2) == .success)

        peer.link.enqueue(.keyboard([2, 0, 4, 0, 0, 0, 0, 0]))
        peer.expect([0x57, 0xab, 0, 2, 8, 2, 0, 4, 0, 0, 0, 0, 0, 0x12])
        peer.reply([0x57, 0xab, 0, 0x82, 1, 0, 0x85])
        let drag = Packet.relative(-4, 5, buttons: 1, wheel: -1)
        let dragFrame: [UInt8] = [0x57, 0xab, 0, 5, 5, 1, 1, 0xfc, 5, 0xff, 0x0e]
        peer.link.enqueue(drag)
        peer.expect(dragFrame)
        peer.reply([0x57, 0xab, 0, 0x85, 1, 0, 0x88])
        peer.link.enqueue(.absolute(Pixel(x: 0x234, y: 0xaef), buttons: 2, wheel: 1))
        peer.expect([0x57, 0xab, 0, 4, 7, 2, 2, 0x34, 2, 0xef, 10, 1, 0x41])
        peer.reply([0x57, 0xab, 0, 0x84, 1, 0, 0x87])
        precondition(peer.ack.wait(timeout: .now() + 2) == .success)

        let keysUp: [UInt8] = [0x57, 0xab, 0, 2, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0x0c]
        peer.link.release()
        peer.expect(keysUp)
        peer.expect([0x57, 0xab, 0, 4, 7, 2, 0, 0x34, 2, 0xef, 10, 0, 0x3e])

        // Release between the cross-screen anchor and the first relative step.
        // Neither the anchor nor a previous drag position may be replayed.
        let neutral: [UInt8] = [0x57, 0xab, 0, 5, 5, 1, 0, 0, 0, 0, 0x0d]
        let prior = Packet.absolute(Pixel(x: 100, y: 200), buttons: 1)
        peer.link.enqueue(prior)
        peer.expect(prior.bytes)
        let anchor = ScreenDirection.right.movement[0]
        precondition(anchor.command == 4 && anchor.payload[1] == 0)
        peer.link.enqueue(anchor)
        peer.expect(anchor.bytes)
        peer.link.release()
        peer.expect(keysUp)
        peer.expect(neutral)

        // Target USB removal releases the drag. Host cable removal ends the link.
        peer.link.enqueue(drag)
        peer.expect(dragFrame)
        peer.reply([0x57, 0xab, 0, 0x81, 8, 0x38, 0, 0, 0, 0, 0, 0, 0, 0xc3])
        precondition(peer.unplugged.wait(timeout: .now() + 2) == .success)
        peer.expect(keysUp)
        peer.expect(neutral)
        peer.hangup()
        precondition(peer.failed.wait(timeout: .now() + 2) == .success)
        precondition(peer.recoverable.wait(timeout: .now()) == .success)
        let unknown = Adapter(baud: 57600)
        unknown.hangup()
        precondition(unknown.failed.wait(timeout: .now() + 2) == .success)
        precondition(unknown.recoverable.wait(timeout: .now()) == .timedOut)

        let quiet = Adapter(baud: 115200)
        precondition(quiet.silent.wait(timeout: .now() + 3) == .success)
        let helper = Packet(command: 6, payload: [1, 2, 3])
        quiet.link.enqueue(helper, unverified: true)
        quiet.link.release(ending: helper)
        quiet.expectQuiet(30)
        for _ in 0..<3 { quiet.reply([0x57, 0xab, 0, 0x85, 1, 0, 0x88]) }
        precondition(quiet.ack.wait(timeout: .now() + 1) == .success)
        precondition(quiet.ready.wait(timeout: .now()) == .timedOut)
        quiet.reply(connected)
        precondition(quiet.ready.wait(timeout: .now() + 1) == .success)

        // A slow UART must still poll during a backlog and deliver every transition.
        let slow = Adapter(baud: 1200)
        slow.reply(connected)
        precondition(slow.ready.wait(timeout: .now() + 1) == .success)
        let move = Packet.relative(127, 0)
        for _ in 0..<500 { slow.link.enqueue(move, motion: true) }
        let key = Packet.keyboard([0, 0, 4, 0, 0, 0, 0, 0])
        let edges: [Packet] = [.relative(0, 0, buttons: 1), .relative(0, 0), key, .keysUp,
                               key, .keysUp, key, .keysUp, key, .keysUp]
        for edge in edges { slow.link.enqueue(edge) }
        var moves = 0, queries = 0, index = 0
        while index < edges.count {
            let bytes = slow.frame()
            if bytes == Packet.info.bytes {
                queries += 1
                slow.reply(connected)
            } else if bytes == move.bytes {
                precondition(index == 0)
                moves += 1
            } else {
                precondition(bytes == edges[index].bytes)
                index += 1
            }
        }
        precondition((1...2).contains(moves) && queries > 0)

        // Only GET_INFO verifies the adapter. Losing the link during an
        // absolute drag must not replay the position or a held key.
        let retry = Adapter(baud: 57600, interval: 0.2)
        retry.reply(connected)
        precondition(retry.ready.wait(timeout: .now() + 1) == .success)
        retry.link.enqueue(key)
        retry.expect(key.bytes)
        retry.link.enqueue(prior)
        retry.expect(prior.bytes)
        for _ in 0..<3 { retry.expect(Packet.info.bytes) }
        precondition(retry.silent.wait(timeout: .now() + 1) == .success)
        retry.expect(keysUp)
        retry.expect(neutral)
        retry.link.enqueue(key) // stale GUI event after the watchdog fired
        retry.reconnect(baud: 57600)
        for _ in 0..<3 { retry.expect(Packet.info.bytes) }
        retry.expectQuiet(330)
        retry.expect(Packet.info.bytes) // fifth probe, at the reduced rate
        retry.reply(connected)
        precondition(retry.ready.wait(timeout: .now() + 1) == .success)
        retry.expect(keysUp)
        retry.expect(neutral)
        retry.expect(Packet.info.bytes)
        retry.reply(connected)
        retry.expect(Packet.info.bytes) // release runs just once

        // Replacing the USB device or changing its speed invalidates the
        // extended retry allowance. Mouse ACKs cannot restore that allowance.
        for (speed, vid, pid) in [(9600, 0x1a86, 0x7523), (57600, 0x1a86, 0x55d4), (57600, 0x1234, 0x7523)] {
            retry.reconnect(baud: speed, vid: vid, pid: pid)
            retry.reply([0x57, 0xab, 0, 0x85, 1, 0, 0x88])
            for _ in 0..<3 { retry.expect(Packet.info.bytes) }
            retry.expectQuiet(850)
        }
        print("Serial link tests passed")
    }

    private static func checkHelper(connected: [UInt8]) {
        let received = DispatchSemaphore(value: 0)
        let peer = Adapter(baud: 57600) { payload in
            precondition(payload == [0x57, 0xab, 0, 1, 0x55])
            received.signal()
        }
        let data: [UInt8] = [0x57, 0xab, 0, 0x87, 5, 0x57, 0xab, 0, 1, 0x55, 0xe6]
        let report = Packet(command: 6, payload: Array(0...15))
        let ending = Packet(command: 6, payload: [0x45, 0x4e, 0x44])
        let endBytes: [UInt8] = [0x57, 0xab, 0, 6, 3, 0x45, 0x4e, 0x44, 0xe2]
        peer.reply(data + connected)
        precondition(peer.ready.wait(timeout: .now() + 1) == .success)
        precondition(received.wait(timeout: .now()) == .timedOut)
        peer.expectQuiet(25) // No helper probe or response to unsolicited data.
        peer.link.enqueue(Packet(command: 6, payload: Array(repeating: 0, count: 65)))
        peer.link.enqueue(report)
        peer.expect(report.bytes)
        peer.link.release(ending: ending)
        peer.link.release() // Duplicate focus loss before the paced END can run.
        peer.expect(endBytes)
        peer.expectQuiet(25) // A helper-only session has no hardware keys or buttons to release.

        let ok: [UInt8] = [0x57, 0xab, 0, 0x86, 1, 0, 0x89]
        let rejected: [UInt8] = [0x57, 0xab, 0, 0x86, 1, 1, 0x8a]
        let error: [UInt8] = [0x57, 0xab, 0, 0xc6, 1, 0xe4, 0xad]
        let readError: [UInt8] = [0x57, 0xab, 0, 0xc7, 1, 0xe4, 0xae]
        peer.reply(ok + ok + ok + rejected + error + readError + data)
        precondition(received.wait(timeout: .now() + 1) == .success)
        precondition(received.wait(timeout: .now()) == .timedOut)
        precondition(peer.ack.wait(timeout: .now()) == .timedOut)
        precondition(peer.failed.wait(timeout: .now()) == .timedOut)
        let drag = Packet.absolute(Pixel(x: 99, y: 456), buttons: 1)
        peer.link.enqueue(drag)
        peer.expect(drag.bytes)
        peer.link.enqueue(report)
        peer.expect(report.bytes)
        peer.link.release(ending: ending)
        peer.expect(Packet.keysUp.bytes)
        peer.expect(Packet.absolute(Pixel(x: 99, y: 456), buttons: 0).bytes)
        peer.expect(endBytes)
        // Keyboard/mouse errors retain the original failure path.
        peer.reply([0x57, 0xab, 0, 0xc5, 1, 0xe4, 0xac])
        precondition(peer.failed.wait(timeout: .now() + 1) == .success)
        precondition(peer.recoverable.wait(timeout: .now()) == .timedOut)

        // The long transmission slot leaves pending reports for release() to
        // remove. END must survive a synchronous stop, without stale motion.
        let slow = Adapter(baud: 1200)
        slow.reply(connected)
        precondition(slow.ready.wait(timeout: .now() + 1) == .success)
        slow.link.enqueue(report)
        slow.expect(report.bytes)
        for _ in 0..<100 { slow.link.enqueue(report, motion: true) }
        slow.link.release(ending: ending)
        slow.link.stop()
        slow.expect(endBytes)
        slow.expectQuiet(20)
    }

    // Match the helper's 16-byte serial payloads without importing the GUI or its timers.
    private static func report(_ op: UInt8, session: UInt8) -> Packet {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0...4] = [0x4a, 0x51, 1, op, session]
        bytes[8] = op == 2 ? 0 : 1
        return Packet(command: 6, payload: bytes)
    }
    private static func begin(_ session: UInt8) -> Packet { report(2, session: session) }
    private static func end(_ session: UInt8) -> Packet { report(6, session: session) }

    private static func checkHelperKeyboard(connected: [UInt8]) {
        let peer = Adapter(baud: 2400)
        peer.reply(connected)
        precondition(peer.ready.wait(timeout: .now() + 1) == .success)
        let key = Packet.keyboard([1, 0, 6, 0, 0, 0, 0, 0])
        peer.link.enqueue(begin(1))
        peer.expect(begin(1).bytes)
        peer.link.enqueue(key)
        peer.expect(key.bytes)
        // The real key-up is queued but has not reached the UART. Cancel
        // stale input, allowing exactly one paced release before the next session.
        peer.link.enqueue(.keysUp)
        peer.link.enqueue(report(3, session: 1), motion: true)
        peer.link.release(ending: end(1))
        peer.link.release()
        peer.link.enqueue(begin(2))
        peer.expectQuiet(15)
        peer.expect(Packet.keysUp.bytes)
        peer.expect(end(1).bytes)
        peer.expect(begin(2).bytes)

        // Once key-up has actually gone out, END must be next. No second
        // key-up and no hardware mouse report may interfere with the helper.
        peer.link.enqueue(key)
        peer.expect(key.bytes)
        peer.link.enqueue(.keysUp)
        peer.expect(Packet.keysUp.bytes)
        peer.link.release(ending: end(2))
        peer.expect(end(2).bytes)
        peer.expectQuiet(25)

        let closing = Adapter(baud: 2400)
        closing.reply(connected)
        precondition(closing.ready.wait(timeout: .now() + 1) == .success)
        closing.link.enqueue(begin(3))
        closing.expect(begin(3).bytes)
        closing.link.enqueue(key)
        closing.link.release(ending: end(3))
        // This key was never transmitted. Do not replay it on the next entry.
        closing.expect(end(3).bytes)
        closing.link.enqueue(begin(4))
        closing.expect(begin(4).bytes)
        closing.link.enqueue(key)
        closing.expect(key.bytes)
        closing.link.release(ending: end(4))
        closing.link.stop()
        closing.expect(Packet.keysUp.bytes)
        closing.expect(end(4).bytes)
        closing.expectQuiet(25)
    }

    private static func checkKeyboardRecovery(connected: [UInt8]) {
        let peer = Adapter(baud: 57600)
        peer.reply(connected)
        precondition(peer.ready.wait(timeout: .now() + 1) == .success)
        let key = Packet.keyboard([2, 0, 0, 0, 0, 0, 0, 0])
        peer.link.enqueue(key)
        peer.expect(key.bytes)
        peer.link.release()
        peer.expect(Packet.keysUp.bytes)
        peer.expectQuiet(25)
        peer.link.enqueue(key)
        peer.expect(key.bytes)
        peer.reply([0x57, 0xab, 0, 0x81, 8, 0x38, 0, 0, 0, 0, 0, 0, 0, 0xc3])
        precondition(peer.unplugged.wait(timeout: .now() + 1) == .success)
        peer.expect(Packet.keysUp.bytes)
        peer.expectQuiet(25)

        // Only the original verified endpoint gets one recovery key-up.
        // An intervening adapter and a second clean reopen must be silent.
        for (pid, recover) in [(0x55d4, false), (0x7523, true), (0x7523, false)] {
            peer.reconnect(baud: 57600, pid: pid)
            peer.reply(connected)
            precondition(peer.ready.wait(timeout: .now() + 1) == .success)
            if recover { peer.expect(Packet.keysUp.bytes) }
            peer.expectQuiet(25)
        }

        // A real drag must still be released at its original location after
        // a keyboard-only key-up, with the previous hardware reset ordering.
        let point = Pixel(x: 177, y: 188)
        let drag = Packet.absolute(point, buttons: 1)
        for packet in [drag, key, .keysUp] {
            peer.link.enqueue(packet)
            peer.expect(packet.bytes)
        }
        peer.link.release()
        peer.expect(Packet.keysUp.bytes)
        peer.expect(Packet.absolute(point, buttons: 0).bytes)
        peer.expectQuiet(25)
    }

    private static func checkRapidReentry(connected: [UInt8]) {
        // Slow the simulated UART so many hover transitions fit into one write slot.
        let peer = Adapter(baud: 4800)
        peer.reply(connected)
        precondition(peer.ready.wait(timeout: .now() + 1) == .success)
        peer.link.enqueue(begin(1))
        peer.expect(begin(1).bytes)
        peer.link.enqueue(report(3, session: 1), motion: true)
        peer.link.release(ending: end(1))
        for id: UInt8 in 2...20 {
            peer.link.enqueue(begin(id))
            peer.link.release(ending: end(id))
        }
        peer.link.release()
        peer.link.enqueue(begin(21))
        // Only session 1 could have started on Windows. A later END would
        // leave it active, causing Windows to reject the next BEGIN.
        peer.expect(end(1).bytes)
        peer.expect(begin(21).bytes)

        // The previous END no longer occupies the slot. Re-enter again before
        // this release is written and verify both boundaries, including shutdown.
        peer.link.release(ending: end(21))
        peer.link.enqueue(begin(22))
        peer.expect(end(21).bytes)
        peer.expect(begin(22).bytes)
        peer.link.release(ending: end(22))
        peer.link.stop()
        peer.expect(end(22).bytes)
        peer.expectQuiet(25)
    }
}
