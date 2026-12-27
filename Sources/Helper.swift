import Foundation
import Combine

// This protocol is carried only by the CH9329 vendor HID collection. A chip
// status (0x86) is never evidence of a running Windows application.
struct HelperFrame: Equatable {
    enum Op: UInt8 {
        case probe = 1, begin, motion, action, pulse, end
        var stage: String {
            switch self {
            case .probe: return "连接检测"
            case .begin: return "开始定位"
            case .motion: return "移动指针"
            case .action: return "点击或滚动"
            case .pulse: return "心跳检测"
            case .end: return "结束控制"
            }
        }
    }
    // Reply byte 14 is a result code. Older assistants use 4 for any
    // rejected operation, so do not infer a more specific cause from it.
    enum Failure: UInt8 {
        case noScreen = 1, paused, expired, rejected, busy, desktopChanged
        case positionDenied, constrained, layoutChanged, clickDenied, readFailed
        var reason: String {
            switch self {
            case .noScreen: return "采集屏不可用"
            case .paused: return "助手已暂停"
            case .expired: return "控制会话已过期"
            case .rejected: return "助手拒绝操作"
            case .busy: return "当前会话忙"
            case .desktopChanged: return "输入桌面已变化"
            case .positionDenied: return "Windows 拒绝定位"
            case .constrained: return "光标受限或被其它程序移动"
            case .layoutChanged: return "采集屏布局变化"
            case .clickDenied: return "Windows 拒绝点击"
            case .readFailed: return "无法读取光标位置"
            }
        }
    }
    let op: Op
    let session: UInt32
    let sequence: UInt16
    let point: Pixel
    let buttons: UInt8
    let wheel: Int

    var packet: Packet {
        var data = [UInt8](repeating: 0, count: 16)
        data[0] = 0x4a
        data[1] = 0x51
        data[2] = 1
        data[3] = op.rawValue
        for i in 0..<4 { data[4+i] = UInt8(truncatingIfNeeded: session >> (8*i)) }
        for (offset, value) in [(8, Int(sequence)), (10, point.x), (12, point.y)] {
            data[offset] = UInt8(truncatingIfNeeded: value)
            data[offset+1] = UInt8(truncatingIfNeeded: value >> 8)
        }
        data[14] = buttons
        data[15] = UInt8(bitPattern: Int8(clamping: wheel))
        return Packet(command: Packet.helperCommand, payload: data)
    }
    static func reply(_ bytes: [UInt8]) -> HelperFrame? {
        guard bytes.count >= 16, bytes.prefix(3).elementsEqual([0x4a,0x51,1]),
              bytes[3] & 0x80 != 0, let op = Op(rawValue: bytes[3] & 0x7f),
              bytes[15] == 0, bytes[14] == 0 || Failure(rawValue: bytes[14]) != nil else { return nil }
        func word(_ i: Int) -> UInt16 { UInt16(bytes[i]) | UInt16(bytes[i+1]) << 8 }
        let id = UInt32(word(4)) | UInt32(word(6)) << 16
        guard id != 0 else { return nil }
        return HelperFrame(op: op, session: id, sequence: word(8),
            point: Pixel(x: Int(word(10)), y: Int(word(12))), buttons: bytes[14], wheel: 0)
    }
}

final class WindowsHelper: ObservableObject {
    @Published private(set) var status = "未启用"
    @Published private(set) var ready = false
    @Published private(set) var roundTripMS: Int?
    @Published private(set) var confirmed = false
    @Published private(set) var testing = false
    @Published private(set) var testResult = ""
    @Published private(set) var lastFailure = ""
    var onLost: (() -> Void)?
    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            if enabled { refresh() }
            else { finish(); clearFailure(); reset("未启用") }
        }
    }
    var running: Bool { session != 0 }
    private var session: UInt32 = 0
    private var probe: UInt32 = 0
    private var sequence: UInt16 = 0
    private var lastProbe = -Double.infinity, lastReply = -Double.infinity, lastPulse = -Double.infinity
    private var prev: Pixel?
    private var held: UInt8 = 0
    private var timer: Timer?
    private var subscriptions = Set<AnyCancellable>()
    private let control: Controller
    private let clock: () -> TimeInterval
    private var now: TimeInterval { clock() }
    private var testIndex = 0
    private var testTimes = [Int]()
    private let targets = [Pixel(x: 2048, y: 2048), Pixel(x: 3650, y: 900),
                           Pixel(x: 860, y: 2980), Pixel(x: 0, y: 2048), Pixel(x: 2048, y: 2048)]
    init(control: Controller, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.control = control
        self.clock = clock
        control.helperData.sink { [weak self] in self?.receive($0) }.store(in: &subscriptions)
        control.$state.removeDuplicates().sink { [weak self] state in
            guard let self, self.enabled else { return }
            // @Published emits before control.state changes. Let the next
            // timer tick send the first probe on the newly ready link.
            if state == .ready { self.reset("等待 Windows 助手") }
            else { self.lost("等待串口就绪") }
        }.store(in: &subscriptions)
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    deinit { timer?.invalidate() }
    private func show(_ label: String) {
        guard label != status else { return }
        status = label
        if enabled && CommandLine.arguments.contains("--diagnostics") { NSLog("Windows 助手 %@", label) }
    }
    private func invalidate(_ message: String) {
        if ready { ready = false }
        if roundTripMS != nil { roundTripMS = nil }
        if lastFailure.isEmpty && !testResult.isEmpty { testResult = "" }
        show(message)
    }
    private func reset(_ message: String) {
        lastProbe = -.infinity
        lastReply = -.infinity
        probe = 0
        invalidate(message)
    }
    func refresh() {
        guard enabled, !running, !testing else { return }
        clearFailure()
        reset(control.state == .ready ? "等待 Windows 助手" : "等待串口就绪")
        tick()
    }
    private func clearFailure() {
        guard !lastFailure.isEmpty else { return }
        lastFailure = ""
        if !testing { testResult = "" }
    }
    private func lost(_ message: String, response: HelperFrame? = nil) {
        guard enabled else { return }
        // An idle probe only checks availability. Keep the operation failure
        // visible until a verified placement, manual refresh or disable.
        if running {
            let stage = response?.op.stage ?? (confirmed ? "控制中" : "开始定位")
            let detail: String
            if let response, let error = HelperFrame.Failure(rawValue: response.buttons) {
                detail = "\(error.reason)（返回码 \(error.rawValue)）"
            } else {
                detail = message
            }
            let point = testing ? "第 \(testIndex + 1) 点 · " : ""
            lastFailure = "\(point)\(stage) · \(detail)"
            testResult = testing ? "测试中止 · \(lastFailure)" : ""
            if CommandLine.arguments.contains("--diagnostics") { NSLog("Windows 助手失败 %@", lastFailure) }
        }
        let notify = running && !testing
        finish()
        reset(message)
        lastReply = now
        if notify { onLost?() }
    }
    private func tick() {
        guard enabled, control.state == .ready else { return }
        if running {
            if now - lastReply >= 0.48 { lost("应答超时，已释放"); return }
            if confirmed && now - lastPulse >= 0.10 {
                lastPulse = now
                send(.pulse, at: Pixel(x: 0, y: 0), buttons: held)
            }
        } else {
            // Paused, unavailable and failure messages also go stale. Do not
            // discard a newer in-flight probe when expiring an older reply.
            if lastReply.isFinite && now - lastReply >= 2.4 {
                lastReply = -.infinity
                invalidate("等待 Windows 助手")
            }
            guard now - lastProbe >= 1 else { return }
            lastProbe = now
            probe = UInt32.random(in: 1...UInt32.max)
            control.send(HelperFrame(op: .probe, session: probe, sequence: 0,
                point: Pixel(x: 0, y: 0), buttons: 0, wheel: 0).packet)
        }
    }
    private func receive(_ bytes: [UInt8]) {
        guard enabled, control.state == .ready, let response = HelperFrame.reply(bytes) else { return }
        if response.op == .probe {
            let received = now
            let elapsed = received - lastProbe
            guard !running, response.session == probe, response.sequence == 0,
                  elapsed >= 0, elapsed < 0.75 else { return }
            probe = 0
            lastReply = received
            let usable = response.buttons == 0 && response.point.x > 0 && response.point.y > 0
            if usable {
                roundTripMS = Int((elapsed * 1000).rounded())
                if !ready { ready = true }
                show("已连接 · 采集屏 \(response.point.x) × \(response.point.y)")
            } else if let error = HelperFrame.Failure(rawValue: response.buttons), error != .noScreen {
                invalidate(error.reason)
            } else {
                invalidate("等待 Windows 本机解锁和采集屏")
            }
            return
        }
        guard running, response.session == session else { return }
        if let error = HelperFrame.Failure(rawValue: response.buttons) {
            lost("\(error.reason)，已释放", response: response)
            return
        }
        switch response.op {
        case .begin:
            guard !confirmed, response.sequence == 0, response.point == prev else { return }
            clearFailure()
            confirmed = true
            if testing {
                testTimes.append(Int(((now - lastPulse) * 1000).rounded()))
                let id = session
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, self.testing, self.session == id else { return }
                    self.testIndex += 1
                    let more = self.testIndex < self.targets.count
                    self.endSession()
                    if more { self.begin(self.targets[self.testIndex]) }
                    else {
                        self.testing = false
                        self.testResult = "5 点已确认 · 往返中位数 \(self.testTimes.sorted()[2]) ms"
                        if CommandLine.arguments.contains("--diagnostics") {
                            NSLog("助手定位测试 %@，各点往返 %@ ms", self.testResult, String(describing: self.testTimes))
                        }
                    }
                }
            }
        case .pulse, .action:
            guard confirmed, sequence &- response.sequence < 128 else { return }
        default: return
        }
        lastReply = now
    }
    private func send(_ op: HelperFrame.Op, at point: Pixel, buttons: UInt8 = 0, wheel: Int = 0) {
        if op != .begin { sequence &+= 1 }
        let packet = HelperFrame(op: op, session: session, sequence: sequence,
                                 point: point, buttons: buttons, wheel: wheel).packet
        control.send(packet, motion: op == .motion)
    }
    func begin(_ point: Pixel) {
        guard enabled, ready, !running else { return }
        prev = point
        probe = 0
        sequence = 0
        held = 0
        session = UInt32.random(in: 1...UInt32.max)
        lastReply = now
        lastPulse = now
        send(.begin, at: point)
    }
    func move(_ point: Pixel, buttons: UInt8, wheel: Int = 0) {
        guard confirmed, running, !testing else { return }
        let action = buttons != held || wheel != 0
        guard action || prev != point else { return }
        prev = point
        held = buttons
        send(action ? .action : .motion, at: point, buttons: buttons, wheel: wheel)
    }
    private func endSession() {
        guard running else { return }
        let ending = HelperFrame(op: .end, session: session, sequence: sequence &+ 1,
                                 point: Pixel(x: 0, y: 0), buttons: 0, wheel: 0).packet
        session = 0
        confirmed = false
        held = 0
        prev = nil
        control.release(ending: ending)
    }
    func finish() {
        testing = false
        endSession()
    }
    func test() {
        guard enabled, ready, !running else { return }
        testIndex = 0
        testTimes = []
        testing = true
        testResult = "仅移动，不点击"
        begin(targets[0])
    }
}
