import Foundation
import Combine

enum LinkState: Equatable {
    case missing, reversed, opening, silent, disconnected, ready, error(String)

    var name: String {
        switch self {
        case .missing: return "未连接串口"
        case .reversed: return "请检查线缆方向"
        case .opening: return "正在检测键鼠"
        case .silent: return "串口已开 · 无应答"
        case .disconnected: return "目标 USB 未就绪"
        case .ready: return "目标 USB 已就绪"
        case .error: return "键鼠连接异常"
        }
    }

    var detail: String {
        switch self {
        case .missing: return "把键鼠线的 USB 串口端接到 Mac，然后选择端口。"
        case .reversed: return "检测到 CH9329 被控端接在本机。请把大头接目标电脑，小头串口端接 Mac。"
        case .opening: return "正在查询 CH9329 版本和目标 USB 状态…"
        case .silent: return "CH9329 未应答。请检查波特率、目标端供电和模式。目标端应提供键盘和鼠标，串口应使用协议模式。"
        case .disconnected: return "CH9329 已应答，目标电脑尚未识别其 USB 接口。请检查目标端连接。"
        case .ready: return "CH9329 已应答，目标电脑已识别 USB 设备。"
        case .error(let description): return description
        }
    }
}

// Only a previously identified WCH adapter with a transport failure can retry
// without a change in the system's port list. Never reopen on a protocol error.
struct SerialRecovery {
    private var attempts: [TimeInterval] = []
    private var pending: (port: PortDiscovery.Port, baud: Int, due: TimeInterval)?
    mutating func cancel() { pending = nil }
    mutating func schedule(port: PortDiscovery.Port?, baud: Int, now: TimeInterval) {
        pending = nil
        attempts.removeAll { now - $0 >= 60 }
        guard let port, port.wch, attempts.count < 3 else { return }
        pending = (port, baud, now + [1.5, 4, 10][attempts.count])
    }
    mutating func take(port: PortDiscovery.Port?, baud: Int, now: TimeInterval) -> Bool {
        guard let pending else { return false }
        guard port == pending.port, baud == pending.baud else { cancel(); return false }
        guard now >= pending.due else { return false }
        cancel()
        attempts.append(now)
        return true
    }
}

final class Controller: ObservableObject {
    let helperData = PassthroughSubject<[UInt8], Never>()
    @Published private(set) var ports = [PortDiscovery.Port]()
    @Published private(set) var path = ""
    @Published private(set) var baud = (UserDefaults.standard.object(forKey: "baud") as? Int) ?? 57600
    @Published private(set) var state: LinkState = .missing
    @Published private(set) var acknowledgements = 0
    @Published private(set) var lastStatus = ""
    @Published var allowUnverified = false
    static let speeds = [9600, 115200, 57600, 38400, 19200, 4800, 2400, 1200, 230400]
    var usable: Bool { state == .ready || (state == .silent && allowUnverified) }
    var canTest: Bool { state == .ready || state == .silent }

    private let link = SerialLink()
    private var wanted = UserDefaults.standard.string(forKey: "port")
    private var timer: Timer?
    private var generation = 0
    private var reversed = false
    private var recovery = SerialRecovery()

    func start() {
        timer?.invalidate()
        scan(force: true)
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.scan() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func scan(force: Bool = false) {
        let discovery = PortDiscovery()
        if !force, discovery.ports == ports, discovery.hidInstead == reversed {
            if case .error = state, !reversed,
               recovery.take(port: ports.first { $0.id == path }, baud: baud,
                             now: ProcessInfo.processInfo.systemUptime) {
                connect(path)
            }
            return
        }
        let previous = ports.first { $0.id == path }
        ports = discovery.ports
        reversed = discovery.hidInstead
        // Only auto-select a single WCH serial adapter. Never switch to an unrelated port.
        if wanted == nil {
            let matches = ports.filter(\.wch)
            if matches.count == 1 { wanted = matches.first?.id }
        }
        let next = ports.first { $0.id == wanted }
        if force || previous != next || next == nil || reversed {
            connect(next?.id ?? "")
        }
    }

    func select(_ port: String) {
        wanted = port
        UserDefaults.standard.set(port, forKey: "port")
        connect(port)
    }

    func speed(_ speed: Int) {
        baud = speed
        UserDefaults.standard.set(speed, forKey: "baud")
        connect(path)
    }

    private func connect(_ selection: String) {
        recovery.cancel()
        let port = reversed ? "" : selection
        generation += 1
        let token = generation
        allowUnverified = false
        acknowledgements = 0
        lastStatus = ""
        path = port
        state = port.isEmpty ? (reversed ? .reversed : .missing) : .opening
        let device = ports.first { $0.id == port }
        link.connect(path: port, baud: baud, vid: device?.vid ?? 0, pid: device?.pid ?? 0) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                switch event {
                case .transportLost:
                    self.recovery.schedule(port: device, baud: self.baud, now: ProcessInfo.processInfo.systemUptime)
                case .state(let s):
                    if s != .silent { self.allowUnverified = false }
                    if self.state != s { self.state = s }
                case .status(let text):
                    self.lastStatus = text
                case .ack(let count):
                    self.acknowledgements = count
                case .helperData(let payload):
                    self.helperData.send(payload)
                }
            }
        }
    }
    func send(_ packet: Packet, motion: Bool = false) {
        if usable { link.enqueue(packet, motion: motion, unverified: state == .silent) }
    }
    func release(ending: Packet? = nil) { link.release(ending: ending) }
    func testPointer() { if canTest { link.testPointer() } }
    func suspend() {
        stop()
        allowUnverified = false
        state = .missing
    }
    func stop() {
        recovery.cancel()
        timer?.invalidate()
        timer = nil
        generation += 1
        link.stop()
    }
}

/// All access to the port, its parser and the output buffer is serialized here.
/// The GUI can cancel queued key presses without blocking behind normal mouse traffic.
final class SerialLink {
    enum Event { case state(LinkState), status(String), ack(Int), helperData([UInt8]), transportLost }
    private struct Endpoint: Hashable {
        let path: String
        let baud, vid, pid: Int
        var identified: Bool { vid > 0 && pid > 0 }
    }
    private struct Hardware: OptionSet {
        let rawValue: UInt8
        static let keyboard = Hardware(rawValue: 1)
        static let mouse = Hardware(rawValue: 2)
    }
    // Kept on the serial queue for this run only. Never carry reports or
    // coordinates across connections, even for a previously verified adapter.
    private var endpoint: Endpoint?
    private var verified = Set<Endpoint>()
    private var possiblyHeld: [Endpoint: Hardware] = [:]
    private let pollInterval: TimeInterval
    private var retryTicksToSkip = 0
    private let queue = DispatchQueue(label: "kvm.serial", qos: .userInteractive)
    private var port: SerialPort?
    private var event: (Event) -> Void = { _ in }
    private var decoder = ReplyDecoder()
    private var pending = Outbox()
    // Keep releases outside the disposable motion and input queue.
    private var pendingKeysUp = false
    private var pendingEnd: Packet?
    private var pumpScheduled = false
    private var generation = 0
    private var counter = 0
    private var ready: LinkState = .opening
    private var queryDue = false
    private var unansweredQueries = 0
    private var testID = 0
    private var needsRelease: Hardware = []
    private var mouseUp = Packet.relative(0, 0)
    private var nextWrite: TimeInterval = 0
    private var poll: DispatchSourceTimer?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(pollInterval: TimeInterval = 2) {
        self.pollInterval = pollInterval
    }

    func connect(path: String, baud: Int, vid: Int = 0, pid: Int = 0, event: @escaping (Event) -> Void) {
        queue.async { [self] in
            close()
            guard !path.isEmpty else { return }
            self.event = event
            let token = generation
            ready = .opening
            decoder = ReplyDecoder()
            counter = 0
            endpoint = Endpoint(path: path, baud: baud, vid: vid, pid: pid)
            retryTicksToSkip = 0
            unansweredQueries = 0
            nextWrite = 0
            // Keep about 80 ms of pure motion at most, or one slow UART frame.
            let delay = Packet.keysUp.sendInterval(baud: baud)
            pending = Outbox(motionLimit: min(8, max(1, Int(0.08 / delay))))
            do {
                port = try SerialPort(path: path, baud: baud, queue: queue) { [weak self] bytes in
                    guard let self, self.generation == token else { return }
                    self.receive(bytes)
                } onDisconnect: { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.fail("串口已断开，请检查键鼠线。", transport: true)
                }
                queue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.write(.info)
                }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 0.9, repeating: pollInterval)
                timer.setEventHandler { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.checkLink()
                }
                poll = timer
                timer.activate()
            } catch {
                let code = (error as? POSIXError)?.code
                let transient = code == .EIO || code == .ENXIO || code == .ENODEV || code == .ENOENT
                fail("无法打开串口，请检查是否被占用。\(error.localizedDescription)", transport: transient)
            }
        }
    }

    private func checkLink() {
        switch ready {
        case .opening:
            update(.silent)
            return
        case .silent:
            // After the initial four probes only a verified endpoint gets
            // one GET_INFO every three ticks, without reopening its port.
            if unansweredQueries >= 4 {
                guard let endpoint, verified.contains(endpoint) else { return }
                if retryTicksToSkip > 0 {
                    retryTicksToSkip -= 1
                    return
                }
            }
        case .ready, .disconnected:
            // Count queries actually written, not time spent waiting for the UART.
            if unansweredQueries >= 3 {
                releaseNow(interrupted: true)
                update(.silent)
                return
            }
        default: return
        }
        queryDue = true
        pump()
    }

    private func receive(_ bytes: [UInt8]) {
        for reply in decoder.read(bytes) {
            // 0x87 is unsolicited. Optional custom HID status/errors neither
            // confirm a keyboard/mouse command nor invalidate the standard link.
            if reply.command == 0x87 {
                if ready == .ready { event(.helperData(reply.payload)) }
                continue
            }
            if [0x86, 0xc6, 0xc7].contains(reply.command) { continue }
            if reply.command == 0x81, reply.payload.count == 8, reply.payload[1] <= 1, let endpoint {
                // Ignore buffered replies from a previous open until this
                // connection has actually written its first GET_INFO.
                guard ready != .opening || unansweredQueries > 0 else { continue }
                verified.insert(endpoint)
                unansweredQueries = 0
                let major = Int(reply.payload[0]) - 0x30
                let lights = reply.payload[2]
                let version = (0...9).contains(major) ? "1.\(major)" : String(format: "%02X", reply.payload[0])
                event(.status("CH9329 v\(version)   ·   Caps Lock \(lights & 2 == 0 ? "关" : "开")"))
                let state: LinkState = reply.payload[1] == 1 ? .ready : .disconnected
                if state == .disconnected && ready != .disconnected {
                    releaseNow(interrupted: true)
                } else if state == .ready && ready != .ready {
                    // Discard stale queued input and cancel any delayed test motion.
                    testID += 1
                    pending.clear()
                    mouseUp = .relative(0, 0)
                    needsRelease.formUnion(possiblyHeld[endpoint] ?? [])
                    if !needsRelease.isEmpty {
                        guard let port else { return }
                        do {
                            try neutralize(on: port)
                        } catch {
                            fail("恢复键鼠时无法释放按键。\(error.localizedDescription)", transport: true)
                            return
                        }
                    }
                }
                // A fresh INFO after normal release confirms traffic is
                // flowing again. A timeout or reconnect cannot clear this flag.
                if state == .ready && needsRelease.isEmpty { possiblyHeld[endpoint] = nil }
                update(state)
            } else if [0x82, 0x84, 0x85].contains(reply.command), reply.payload == [0] {
                // Even a release packet can be acknowledged after USB disconnect.
                // Only a GET_INFO reply can confirm the state of the target.
                counter += 1
                if counter < 4 || counter % 16 == 0 { event(.ack(counter)) }
            } else if reply.command >= 0xc0 || [0x82,0x84,0x85].contains(reply.command) {
                fail(String(format: "芯片返回错误 %02X / %02X，请检查工作模式并重连。", reply.command, reply.payload.first ?? 0))
                return
            }
        }
    }

    private func update(_ state: LinkState) {
        if state != ready { ready = state; event(.state(state)) }
    }
    func enqueue(_ packet: Packet, motion: Bool = false, unverified: Bool = false) {
        queue.async { [self] in
            guard port != nil, ready == (unverified ? .silent : .ready) else { return }
            guard packet.payload.count <= Packet.maxPayload else { return }
            if packet.command == Packet.helperCommand {
                guard ready == .ready else { return }
            } else {
                testID += 1
            }
            pending.append(packet, motion: motion)
            pump()
        }
    }
    private func pump() {
        guard !pumpScheduled, pendingKeysUp || pendingEnd != nil || queryDue || pending.count > 0 else { return }
        let token = generation
        pumpScheduled = true
        queue.asyncAfter(deadline: .now() + max(0, nextWrite - now)) { [weak self] in
            guard let self, self.generation == token else { return }
            self.pumpScheduled = false
            // A hardware release may have extended the busy interval after scheduling.
            guard self.now >= self.nextWrite else { self.pump(); return }
            if self.pendingKeysUp {
                self.pendingKeysUp = false
                self.write(.keysUp)
            } else if let ending = self.pendingEnd {
                self.pendingEnd = nil
                self.write(ending)
            } else if self.queryDue {
                self.queryDue = false
                self.write(.info)
            } else if let packet = self.pending.pop() {
                self.write(packet)
            }
            self.pump()
        }
    }
    private func send(_ packet: Packet, to port: SerialPort) throws {
        try port.send(packet.bytes)
        if let endpoint {
            nextWrite = max(nextWrite, now) + packet.sendInterval(baud: endpoint.baud)
        }
    }
    private func write(_ packet: Packet) {
        guard let port else { return }
        do {
            try send(packet, to: port)
            if packet.command == 1 {
                unansweredQueries += 1
                if unansweredQueries >= 4 { retryTicksToSkip = 2 }
            } else if packet.command == 2 {
                if packet == .keysUp {
                    needsRelease.remove(.keyboard)
                } else {
                    needsRelease.insert(.keyboard)
                    markHeld(.keyboard)
                }
            } else if packet.command == 4 || packet.command == 5 {
                needsRelease.insert(.mouse)
                if packet.payload[1] != 0 { markHeld(.mouse) }
                // Only an active absolute drag needs its coordinates on release.
                // Replaying a button-free cross-screen anchor would jump back.
                if packet.command == 4 && packet.payload[1] != 0 {
                    var payload = packet.payload
                    payload[1] = 0
                    payload[6] = 0
                    mouseUp = Packet(command: 4, payload: payload)
                } else {
                    mouseUp = .relative(0, 0)
                }
            }
        } catch { fail("串口写入失败。\(error.localizedDescription)", transport: true) }
    }
    private func markHeld(_ hardware: Hardware) {
        guard let endpoint, verified.contains(endpoint) else { return }
        possiblyHeld[endpoint, default: []].formUnion(hardware)
    }
    private func neutralize(on port: SerialPort) throws {
        // Physical pointer control keeps its original full reset. A helper
        // session uses only the keyboard interface and ends its own drag.
        pendingKeysUp = false
        try send(.keysUp, to: port)
        if needsRelease.contains(.mouse) { try send(mouseUp, to: port) }
        needsRelease = []
    }
    func testPointer() {
        queue.async { [self] in
            guard let port, ready == .ready || ready == .silent else { return }
            testID += 1
            let token = testID
            write(.relative(72, 0))
            queue.asyncAfter(deadline: .now() + 0.55) { [weak self, weak port] in
                guard let self, let port, self.testID == token, self.port === port, self.ready == .ready || self.ready == .silent else { return }
                self.write(.relative(-72, 0))
            }
        }
    }
    func release(ending: Packet? = nil) {
        queue.async { [self] in
            releaseNow()
            guard let ending, ending.command == Packet.helperCommand,
                  ending.payload.count <= Packet.maxPayload, ready == .ready, port != nil else { return }
            // A newer Begin is still in the unsent queue until the previous
            // End has gone out. Keep that earlier End across rapid re-entry.
            if pendingEnd == nil { pendingEnd = ending }
            pump()
        }
    }
    private func releaseNow(interrupted: Bool = false) {
        testID += 1
        pending.clear()
        if interrupted {
            pendingEnd = nil
            mouseUp = .relative(0, 0)
        }
        pendingKeysUp = false
        guard !needsRelease.isEmpty, let port else { return }
        if !interrupted && needsRelease == .keyboard {
            // A key-down may still be on the wire. Give the release its own
            // UART slot before END, even if a second focus change clears pending.
            pendingKeysUp = true
            pump()
            return
        }
        do {
            try neutralize(on: port)
        } catch {
            // Keep the endpoint marked until neutral reports have actually been written.
            markHeld(needsRelease)
            if !interrupted { fail("松开键鼠时串口写入失败，请检查连接。", transport: true) }
        }
        mouseUp = .relative(0, 0)
    }
    private func close() {
        generation += 1
        poll?.cancel()
        poll = nil
        pumpScheduled = false
        queryDue = false
        // stop() can run immediately after release(). Flush only to the original
        // verified port, never carry an END across a reconnect.
        let ending = pendingEnd
        releaseNow(interrupted: true)
        if let ending, ready == .ready, let port { try? send(ending, to: port) }
        needsRelease = [] // The endpoint-specific marker survives; queued input never does.
        if let endpoint, !endpoint.identified {
            verified.remove(endpoint)
            possiblyHeld[endpoint] = nil
        }
        endpoint = nil
        port?.close()
        port = nil
    }
    private func fail(_ reason: String, transport: Bool = false) {
        if transport, let endpoint, endpoint.identified, verified.contains(endpoint) { event(.transportLost) }
        close()
        update(.error(reason))
    }
    func stop() { queue.sync { close() } }
}
