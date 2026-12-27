import Foundation
import CoreGraphics

@main
enum WireTests {
    static func main() {
        let view = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let video = CGSize(width: 1920, height: 1080)
        func point(_ x: CGFloat, _ y: CGFloat, clamp: Bool = false) -> Pixel? {
            Pixel.map(CGPoint(x: x, y: y), inside: view, video: video, clamp: clamp)
        }
        precondition(point(0, 787.5) == Pixel(x: 0, y: 0))
        precondition(point(600, 450) == Pixel(x: 2048, y: 2048))
        precondition(point(1200, 112.5) == Pixel(x: 4095, y: 4095))
        precondition(point(0, 850) == nil)
        precondition(point(-42, 850, clamp: true) == Pixel(x: 0, y: 0))
        checkHelperFrames()
        precondition(Packet.relative(-128, 127, wheel: -128).payload == [1, 0, 128, 127, 129])
        let hd = CGRect(origin: .zero, size: video)
        precondition(Pixel.map(CGPoint(x: 95, y: 200), inside: hd, video: video, aspect: .laptop) == nil)
        precondition(Pixel.map(CGPoint(x: 96, y: 1080), inside: hd, video: video, aspect: .laptop) == Pixel(x: 0, y: 0))
        precondition(Pixel.map(CGPoint(x: 1824, y: 0), inside: hd, video: video, aspect: .laptop) == Pixel(x: 4095, y: 4095))
        precondition(Pixel.map(CGPoint(x: 60, y: 787.5), inside: view, video: video, aspect: .laptop) == Pixel(x: 0, y: 0))
        var decoder = ReplyDecoder()
        let ack = Packet(command: 0x82, payload: [0])
        let broken = [0x57, 0xab, 0, 0x82, 1, 0, 0] as [UInt8]
        precondition(decoder.read(broken + ack.bytes.prefix(3)).isEmpty)
        precondition(decoder.read(Array(ack.bytes.dropFirst(3)) + ack.bytes) == [ack, ack])
        var box = Outbox()
        let drag = Packet.relative(0,0,buttons: 1)
        box.append(.relative(10, -5), motion: true)
        box.append(.relative(15, 15), motion: true)
        box.append(.relative(120, 1), motion: true)
        box.append(drag)
        box.append(.relative(1,1,buttons: 1), motion: true)
        box.append(.keysUp)
        precondition(box.count == 5)
        precondition(box.pop() == .relative(25,10))
        precondition(box.pop() == .relative(120,1))
        precondition(box.pop() == drag)
        precondition(box.pop() == .relative(1,1,buttons: 1))
        precondition(box.pop() == .keysUp)
        precondition(box.pop() == nil)

        // Three 70-count moves fit into two reports without losing distance.
        var slow = Outbox(motionLimit: 2)
        for _ in 0..<3 { slow.append(.relative(70, -50), motion: true) }
        precondition(slow.count == 2)
        precondition(slow.pop() == .relative(105, -75))
        precondition(slow.pop() == .relative(105, -75))
        for _ in 0..<500 { slow.append(.relative(-127, 0), motion: true) }
        precondition(slow.count == 2)
        precondition(slow.pop() == .relative(-127, 0))
        slow.clear()

        let scroll = Packet.relative(0, 0, buttons: 1, wheel: -1)
        let edges = [drag, scroll, Packet.keyboard([0, 0, 4, 0, 0, 0, 0, 0]), .keysUp, .relative(0, 0)]
        for edge in edges {
            for _ in 0..<100 { slow.append(.relative(127, 0, buttons: 1), motion: true) }
            slow.append(edge)
        }
        precondition(slow.count <= edges.count + 2)
        var surviving: [Packet] = []
        while let packet = slow.pop() {
            if packet != .relative(127, 0, buttons: 1) { surviving.append(packet) }
        }
        precondition(surviving == edges)

        let latest = Packet.absolute(Pixel(x: 2222, y: 777), buttons: 0)
        slow.append(.absolute(Pixel(x: 42, y: 12), buttons: 0), motion: true)
        slow.append(latest, motion: true)
        precondition(slow.pop() == latest && slow.count == 0)
        for (side, x, y) in [(ScreenDirection.left,-1,0), (.right,1,0), (.up,0,-1), (.down,0,1)] {
            let jump = side.movement
            precondition(jump.count == 9)
            let start = jump[0].payload
            precondition(jump[0].command == 4 && start[1] == 0 && start[6] == 0)
            precondition(Int(start[2]) + 256 * Int(start[3]) == 2048 + 2040 * x)
            precondition(Int(start[4]) + 256 * Int(start[5]) == 2048 + 2040 * y)
            precondition(jump.dropFirst().allSatisfy { $0 == Packet.relative(x * 48,y * 48) })
        }
        print("Wire tests passed")
    }

    private static func checkHelperFrames() {
        let report = Packet(command: 6, payload: Array(0...15))
        precondition(report.bytes == [0x57, 0xab, 0, 6, 16, 0, 1, 2, 3, 4, 5, 6,
                                      7, 8, 9, 10, 11, 12, 13, 14, 15, 0x90])
        precondition(report.sendInterval(baud: 57600) == 0.005)
        precondition(report.sendInterval(baud: 9600) == 0.025)
        let full = Packet(command: 6, payload: Array(0...63))
        precondition(full.sendInterval(baud: 57600) == 0.0125)
        precondition(Packet.keysUp.sendInterval(baud: 9600) == 160.0 / 9600)

        var decoder = ReplyDecoder()
        let incoming = Packet(command: 0x87, payload: full.payload)
        let status = Packet(command: 0x86, payload: [0])
        precondition(decoder.read(Array(incoming.bytes.prefix(51))).isEmpty)
        precondition(decoder.read(Array(incoming.bytes.dropFirst(51)) + status.bytes) == [incoming, status])

        // Adjacent pure helper motion is opaque and replaceable. Reports with
        // the same command but no motion flag are barriers, even if identical.
        var buffer = Outbox()
        let edge = Packet(command: 6, payload: [1])
        let latest = Packet(command: 6, payload: [2, 0xff])
        let pointer = Packet.relative(5, -3)
        for _ in 0..<500 { buffer.append(report, motion: true) }
        buffer.append(latest, motion: true)
        buffer.append(edge)
        buffer.append(edge)
        buffer.append(report, motion: true)
        buffer.append(pointer, motion: true)
        buffer.append(full, motion: true)
        buffer.append(.keysUp)
        buffer.append(report, motion: true)
        for packet in [latest, edge, edge, report, pointer, full, .keysUp, report] {
            precondition(buffer.pop() == packet)
        }
        precondition(buffer.count == 0)
    }
}
