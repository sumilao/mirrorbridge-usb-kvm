import Foundation
import Combine

// Compile only with Wire.swift and Helper.swift. No serial or HID device is opened.
final class Controller {
    enum State { case ready, disconnected, opening }
    @Published var state = State.disconnected
    let helperData = PassthroughSubject<[UInt8], Never>()
    var sent: [Packet] = []
    var endings: [Packet] = []

    func send(_ packet: Packet, motion: Bool = false) {
        precondition(state == .ready && packet.command == 6)
        sent.append(packet)
    }
    func release(ending: Packet?) {
        if let ending { endings.append(ending) }
    }
    func reply(_ packet: Packet, status: UInt8 = 0) {
        var data = packet.payload
        if data[3] == 1 { data[10..<14] = [0x80, 7, 0x38, 4] } // 1920 × 1080
        data[3] |= 0x80
        data[14] = status
        data[15] = 0
        helperData.send(data)
    }
}

@main
enum HelperStatusTests {
    static func main() {
        let control = Controller()
        var now: TimeInterval = 100
        let helper = WindowsHelper(control: control, clock: { now })
        func tick() {
            // Pump the normal 50 ms timer. Only the simulated clock ages probes.
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.09))
        }
        func probe() -> Packet {
            let packet = control.sent.last!
            precondition(packet.payload.count == 16 && packet.payload[3] == 1)
            return packet
        }
        func checkUnavailable(_ message: String) {
            precondition(!helper.ready && helper.roundTripMS == nil && helper.status == message)
        }
        let waiting = "等待 Windows 助手"
        helper.refresh()
        checkUnavailable("未启用")
        helper.enabled = true
        helper.refresh()
        checkUnavailable("等待串口就绪")
        precondition(control.sent.isEmpty)

        control.state = .ready
        tick()
        checkUnavailable(waiting)
        precondition(control.sent.count == 1)
        let old = probe()
        control.state = .opening
        control.reply(old)
        checkUnavailable("等待串口就绪")
        control.state = .ready
        tick()
        precondition(control.sent.count == 2 && probe() != old)
        control.reply(old)
        checkUnavailable(waiting)
        now += 0.0126
        control.reply(probe())
        precondition(helper.ready && helper.roundTripMS == 13 && helper.status.contains("采集屏 1920 × 1080"))
        now += 0.1
        control.reply(probe(), status: 2) // duplicate
        precondition(helper.ready && helper.roundTripMS == 13)

        // Periodic measurement replaces the previous sample. A manual refresh
        // supersedes an outstanding probe, but only when no session is active.
        now += 1
        tick()
        now += 0.027
        control.reply(probe())
        precondition(helper.ready && helper.roundTripMS == 27)
        helper.refresh()
        let superseded = probe()
        helper.refresh()
        control.reply(superseded)
        checkUnavailable(waiting)
        now += 0.76
        control.reply(probe())
        checkUnavailable(waiting)
        for status: UInt8 in [0, 1, 2] {
            helper.refresh()
            control.reply(probe(), status: status)
            if status == 0 { precondition(helper.ready && helper.roundTripMS == 0) }
            else { checkUnavailable(status == 2 ? "助手已暂停" : "等待 Windows 本机解锁和采集屏") }
            now += 2.1
            tick()
            let outstanding = probe()
            now += 0.35
            tick()
            checkUnavailable(waiting)
            control.reply(outstanding)
            precondition(helper.ready && helper.roundTripMS == 350)
        }

        var losses = 0
        helper.onLost = { losses += 1 }
        helper.begin(Pixel(x: 42, y: 123))
        let count = control.sent.count
        let begin = control.sent.last!
        helper.refresh()
        precondition(helper.running && !helper.confirmed && control.sent.count == count)
        control.reply(begin)
        helper.refresh()
        precondition(helper.confirmed && control.sent.count == count)
        control.state = .disconnected
        checkUnavailable("等待串口就绪")
        precondition(!helper.running && !helper.confirmed && losses == 1 && control.endings.count == 1)
        control.state = .ready
        tick()
        control.reply(begin)
        checkUnavailable(waiting)
        control.reply(probe())
        helper.begin(Pixel(x: 123, y: 42))
        now += 0.5
        tick()
        checkUnavailable("应答超时，已释放")
        precondition(helper.lastFailure.contains("开始定位") && helper.lastFailure.contains("应答超时"))
        precondition(losses == 2 && control.endings.count == 2)
        now += 2.5
        tick()
        checkUnavailable(waiting)
        control.reply(probe())
        precondition(helper.ready && !helper.lastFailure.isEmpty)

        // Reproduce a healthy probe followed by a rejection at the first
        // point. The next automatic probe must not hide the reason or retry.
        helper.test()
        let first = control.sent.last!
        now += 0.013
        control.reply(first, status: 4)
        let failure = helper.lastFailure
        precondition(!helper.running && !helper.testing && !helper.confirmed)
        precondition(failure.contains("第 1 点") && failure.contains("开始定位") &&
                     failure.contains("助手拒绝操作") && failure.contains("返回码 4"))
        precondition(helper.testResult.contains("测试中止") && helper.testResult.contains(failure))
        let sent = control.sent.count
        tick()
        precondition(control.sent.count == sent + 1)
        now += 0.013
        control.reply(probe())
        control.reply(first)
        precondition(helper.ready && helper.roundTripMS == 13 && helper.lastFailure == failure &&
                     helper.testResult.contains(failure))
        precondition(!helper.running && control.sent.count == sent + 1)

        // Wrong-session, unknown-code and wrong-point acknowledgments cannot
        // confirm a new placement or clear the previous diagnostic.
        helper.test()
        let retry = control.sent.last!
        control.reply(first)
        control.reply(retry, status: 12)
        var wrong = retry.payload
        wrong[10] ^= 1
        control.reply(Packet(command: 6, payload: wrong))
        precondition(!helper.confirmed && helper.lastFailure == failure)
        control.reply(retry)
        precondition(helper.confirmed && helper.lastFailure.isEmpty)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        let second = control.sent.last!
        precondition(second.payload[3] == 2 && second != retry)
        control.reply(second, status: 8)
        precondition(helper.lastFailure.contains("第 2 点") && helper.lastFailure.contains("返回码 8"))
        precondition(helper.testResult.contains("光标受限") && !helper.testing && !helper.running)
        control.state = .disconnected
        control.state = .ready
        tick()
        control.reply(probe())
        precondition(helper.testResult.contains("第 2 点") && helper.lastFailure.contains("返回码 8"))
        helper.refresh()
        precondition(helper.lastFailure.isEmpty && helper.testResult.isEmpty)

        let reasons = ["采集屏不可用", "助手已暂停", "控制会话已过期", "助手拒绝操作",
                       "当前会话忙", "输入桌面已变化", "Windows 拒绝定位", "光标受限",
                       "采集屏布局变化", "Windows 拒绝点击", "无法读取光标位置"]
        for (index, reason) in reasons.enumerated() {
            let code = UInt8(index + 1)
            helper.refresh()
            control.reply(probe())
            helper.begin(Pixel(x: 777, y: 42))
            if code == 10 {
                control.reply(control.sent.last!)
                helper.move(Pixel(x: 778, y: 42), buttons: 1)
            }
            control.reply(control.sent.last!, status: code)
            precondition(!helper.running && !helper.confirmed && !helper.ready && helper.roundTripMS == nil)
            precondition(helper.lastFailure.contains(code == 10 ? "点击或滚动" : "开始定位"))
            precondition(helper.lastFailure.contains(reason) && helper.lastFailure.contains("返回码 \(code)"))
        }
        helper.enabled = false
        control.reply(first)
        checkUnavailable("未启用")
        precondition(helper.lastFailure.isEmpty && helper.testResult.isEmpty)
        print("Helper status tests passed")
    }
}
