// Non-input HID handshake. Run only when the Mac app is closed.
// swiftc Sources/{Wire,Controller,PortDiscovery,SerialPort,Helper}.swift Tools/ProbeHelper.swift -o .build/probe-helper
import Foundation
import Combine

@main
enum Handshake {
    static func main() {
        let driver = Controller()
        var results = [Int]()
        var waiting = [UInt32:(TimeInterval,Int)]()
        var tokens = Set<AnyCancellable>()
        var started = false
        var lengths = [Int](repeating: 16, count: 6)
        driver.$state.sink { s in print(s.name) }.store(in:&tokens)
        driver.helperData.sink { data in
            guard let message = HelperFrame.reply(data), message.op == .probe,
                  let (sent, size) = waiting.removeValue(forKey: message.session) else {
                print("未匹配的 HID 应答，长度", data.count)
                return
            }
            let time = Int((ProcessInfo.processInfo.systemUptime - sent) * 1000)
            print("发",size,"收",data.count,"状态",message.buttons,"尺寸",message.point,"往返",time,"ms")
            results.append(time)
        }.store(in:&tokens)
        driver.start()
        let end = Date(timeIntervalSinceNow: 5)
        var next = Date()
        while Date() < end {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            if driver.state == .ready && driver.baud == 57600 && driver.ports.contains(where: {$0.wch && $0.id == driver.path}) && Date() >= next {
                if lengths.isEmpty { break }
                started = true
                let size = lengths.removeFirst()
                let id = UInt32.random(in: 1...UInt32.max)
                let packet = HelperFrame(op: .probe, session:id, sequence:0, point: Pixel(x:0,y:0), buttons:0, wheel:0).packet
                waiting[id] = (ProcessInfo.processInfo.systemUptime, size)
                driver.send(Packet(command: packet.command, payload: Array(packet.payload.prefix(size))))
                next = Date(timeIntervalSinceNow: 0.25)
            }
        }
        driver.stop()
        print("探测",started,"已收到",results.count,"份匹配的 Windows 助手应答")
        if results.isEmpty { exit(1) }
    }
}
