// A Swift producer and verifier around the actual Windows Session parser.
// The pipe carries base64-encoded HID payloads, one frame per line.
import Foundation

@main
enum ProtocolPeer {
    static let id: UInt32 = 0xFC0000C2
    static func main() {
        if CommandLine.arguments.last == "verify" {
            let expected: [(HelperFrame.Op, UInt16, Pixel)] = [
                (.probe, 0, Pixel(x: 1920, y: 1080)),
                (.begin, 0, Pixel(x: 0, y: 0)),
                (.action, 1, Pixel(x: 0, y: 0)),
                (.action, 8194, Pixel(x: 0, y: 0)),
                (.action, 8195, Pixel(x: 0, y: 0))
            ]
            for (op, seq, point) in expected {
                guard let text = readLine(), let data = Data(base64Encoded: text),
                      let reply = HelperFrame.reply(Array(data)), reply.session == id,
                      reply.op == op, reply.sequence == seq, reply.point == point,
                      reply.buttons == 0 else { fatalError("Unexpected response for sequence \(seq)") }
            }
            precondition(readLine() == nil)
            print("Swift / C# helper protocol passed (8,192 motion reports)")
            return
        }

        var sequence: UInt16 = 0
        func emit(_ op: HelperFrame.Op, axis: Int = 0, buttons: UInt8 = 0, wheel: Int = 0) {
            let frame = HelperFrame(op: op, session: id, sequence: sequence, point: Pixel(x: axis, y: axis),
                                    buttons: buttons, wheel: wheel)
            print(Data(frame.packet.payload).base64EncodedString())
            if op != .probe { sequence &+= 1 }
        }
        emit(.probe)
        emit(.begin)
        emit(.action, buttons: 1)
        for i in 0...4095 { emit(.motion, axis: i, buttons: 1) }
        for i in (0...4095).reversed() { emit(.motion, axis: i, buttons: 1) }
        emit(.action)
        emit(.action, wheel: -3)
        emit(.end)
    }
}
