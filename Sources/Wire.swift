import Foundation
import CoreGraphics

/// CH9329 protocol, address 0. All mouse coordinates have their origin at the upper left.
struct Packet: Equatable {
    let command: UInt8
    let payload: [UInt8]

    static let helperCommand: UInt8 = 0x06
    static let maxPayload = 64

    // 8N1 serial frames use ten bits per byte. Keep the existing 16-byte
    // minimum slot for keyboard/mouse and allow two spare bytes for longer frames.
    func sendInterval(baud: Int) -> TimeInterval {
        let byteCount = max(16, payload.count + 6 + 2)
        return max(0.005, Double(byteCount) * 10 / Double(max(1, baud)))
    }

    var bytes: [UInt8] {
        let data = [0x57, 0xab, 0, command, UInt8(payload.count)] + payload
        return data + [data.reduce(0, &+)]
    }

    static let info = Packet(command: 1, payload: [])
    static func keyboard(_ report: [UInt8]) -> Packet {
        precondition(report.count == 8)
        return Packet(command: 2, payload: report)
    }
    static let keysUp = keyboard(Array(repeating: 0, count: 8))
    static func absolute(_ point: Pixel, buttons: UInt8, wheel: Int = 0) -> Packet {
        let x = point.x, y = point.y
        return Packet(command: 4, payload: [
            2, buttons, UInt8(x & 255), UInt8(x >> 8), UInt8(y & 255), UInt8(y >> 8),
            UInt8(bitPattern: Int8(clamping: max(-127, wheel)))
        ])
    }
    static func relative(_ dx: Int, _ dy: Int, buttons: UInt8 = 0, wheel: Int = 0) -> Packet {
        Packet(command: 5, payload: [1, buttons] + [dx, dy, max(-127, wheel)].map { UInt8(bitPattern: Int8(clamping: $0)) })
    }
}

enum DesktopAspect: String, CaseIterable {
    case full = "跟随采集画面"
    case laptop = "16∶10"
    case wide = "16∶9"
    case classic = "4∶3"

    // The HDMI source itself may add bars before the UVC image reaches the Mac.
    func contentSize(in video: CGSize) -> CGSize {
        let ratio: CGFloat
        switch self {
        case .full: return video
        case .laptop: ratio = 16.0 / 10
        case .wide: ratio = 16.0 / 9
        case .classic: ratio = 4.0 / 3
        }
        let h = min(video.height, video.width / ratio)
        return CGSize(width: h * ratio, height: h)
    }
}

struct Pixel: Equatable {
    var x: Int
    var y: Int
    static func region(inside view: CGRect, video: CGSize, aspect: DesktopAspect = .full) -> CGRect {
        guard video.width > 0 && video.height > 0 && view.width > 0 && view.height > 0 else { return .zero }
        let scale = min(view.width / video.width, view.height / video.height)
        let content = aspect.contentSize(in: video)
        let width = content.width * scale, height = content.height * scale
        return CGRect(x: view.midX - width / 2, y: view.midY - height / 2, width: width, height: height)
    }
    /// AppKit's unflipped coordinates within a resizeAspect preview, excluding letterbox bars.
    static func map(_ p: CGPoint, inside view: CGRect, video: CGSize, aspect: DesktopAspect = .full, clamp: Bool = false) -> Pixel? {
        let area = region(inside: view, video: video, aspect: aspect)
        guard !area.isEmpty else { return nil }
        let px = (p.x - area.midX) / area.width + 0.5
        let py = (area.midY - p.y) / area.height + 0.5
        guard px.isFinite, py.isFinite, clamp || ((0...1).contains(px) && (0...1).contains(py)) else { return nil }
        func axis(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 4095).rounded()) }
        return Pixel(x: axis(px), y: axis(py))
    }
}

struct ReplyDecoder {
    private var buffer: [UInt8] = []
    mutating func read(_ input: [UInt8]) -> [Packet] {
        var result: [Packet] = []
        buffer += input
        while buffer.count >= 5 {
            guard buffer[0] == 0x57, buffer[1] == 0xab, buffer[2] == 0,
                  buffer[3] >= 0x80, buffer[4] <= Packet.maxPayload else { buffer.removeFirst(); continue }
            let size = 6 + Int(buffer[4])
            if buffer.count < size { break }
            guard buffer.prefix(size-1).reduce(0, &+) == buffer[size-1] else {
                buffer.removeFirst()
                continue
            }
            result.append(Packet(command: buffer[3], payload: Array(buffer[5..<(size-1)])))
            buffer.removeFirst(size)
        }
        return result
    }
}

/// Replace only adjacent motion packets. A button transition, key or scroll is always a barrier.
struct Outbox {
    private struct Item { var packet: Packet; let motion: Bool }
    private var items: [Item] = []
    private let motionLimit: Int
    private var moves = 0
    init(motionLimit: Int = 8) { self.motionLimit = max(1, motionLimit) }
    var count: Int { items.count }
    mutating func pop() -> Packet? {
        guard !items.isEmpty else { return nil }
        let item = items.removeFirst()
        if item.motion { moves -= 1 }
        return item.packet
    }
    mutating func clear() {
        items.removeAll(keepingCapacity: true)
        moves = 0
    }
    mutating func append(_ packet: Packet, motion: Bool = false) {
        let pointerMove = (packet.command == 4 || packet.command == 5) && packet.payload.last == 0
        guard motion, pointerMove || packet.command == Packet.helperCommand else {
            items.append(Item(packet: packet, motion: false))
            return
        }
        if merge(packet) { return }
        // At saturation keep the most recent direction. Never evict a key,
        // button transition, scroll or explicit cross-screen command.
        if moves == motionLimit, let oldest = items.firstIndex(where: \.motion) {
            items.remove(at: oldest)
            moves -= 1
        }
        items.append(Item(packet: packet, motion: true))
        moves += 1
    }

    private mutating func merge(_ packet: Packet) -> Bool {
        // Helper motion contains an absolute target in an opaque payload.
        // Never interpret its bytes as a button mask or relative displacement.
        if packet.command == Packet.helperCommand {
            guard let last = items.last, last.motion, last.packet.command == packet.command else { return false }
            items[items.count - 1].packet = packet
            return true
        }
        func signed(_ byte: UInt8) -> Int { Int(Int8(bitPattern: byte)) }
        let buttons = packet.payload[1]
        var x = signed(packet.payload[2]), y = signed(packet.payload[3])
        for i in items.indices.reversed() {
            let old = items[i]
            guard old.motion, old.packet.command == packet.command,
                  old.packet.payload[1] == buttons else { break }
            if packet.command == 4 {
                items[i].packet = packet
                return true
            }
            x += signed(old.packet.payload[2])
            y += signed(old.packet.payload[3])
            // Normally touch only the last packet. At capacity, repack a
            // contiguous drag over more slots if that preserves all movement.
            let capacity = 127 * (items.count - i)
            let required = max(abs(x), abs(y))
            if required <= capacity || items.count - i == motionLimit {
                if required > capacity {
                    x = x * capacity / required
                    y = y * capacity / required
                }
                for j in i..<items.count {
                    let left = items.count - j
                    let dx = x / left, dy = y / left
                    items[j].packet = .relative(dx, dy, buttons: buttons)
                    x -= dx
                    y -= dy
                }
                return true
            }
            if moves < motionLimit { break }
        }
        return false
    }
}

/// Windows normally maps an absolute USB mouse to the primary monitor. Position
/// it near the selected edge first, then cross the boundary with relative motion.
/// All reports are button-free. The ensuing session must stay in relative mode.
enum ScreenDirection: String, CaseIterable {
    case left = "左", right = "右", up = "上", down = "下"
    var symbol: String {
        switch self {
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        }
    }
    var movement: [Packet] {
        let dx: Int, dy: Int
        switch self {
        case .left: (dx, dy) = (-1, 0)
        case .right: (dx, dy) = (1, 0)
        case .up: (dx, dy) = (0, -1)
        case .down: (dx, dy) = (0, 1)
        }
        let start = Pixel(x: 2048 + dx * 2040, y: 2048 + dy * 2040)
        return [.absolute(start, buttons: 0)] + Array(repeating: .relative(48 * dx, 48 * dy), count: 8)
    }
}
