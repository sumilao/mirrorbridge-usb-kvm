// Run with test.sh. Use an invisible window, stubbed stream and a spy transport.
// No system events are posted, and no actual USB device is opened.
import AppKit
import AVFoundation
import Combine

final class VideoCapture {
    enum State { case live, stalled }
    @Published var state = State.live
    @Published var deviceID = "capture-A"
    let size = CGSize(width: 1920, height: 1080)
    var supportsArrow = false
    var arrow: ArrowSample?
    let previewLayer = AVSampleBufferDisplayLayer()
}

final class Controller {
    enum State { case ready, disconnected }
    @Published var state = State.ready
    var usable: Bool { state == .ready }
    var releases = 0
    var sent: [Packet] = []
    func send(_ packet: Packet, motion: Bool = false) { sent.append(packet) }
    let helperData = PassthroughSubject<[UInt8], Never>()
    func release(ending: Packet? = nil) {
        releases += 1
        if let ending { sent.append(ending) }
    }
}

private final class TestApp: NSApplication {
    override var isActive: Bool { true }
}

private final class TestWindow: NSWindow {
    var pointer = CGPoint(x: 400, y: 300)
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override var isKeyWindow: Bool { true }
}

private final class TestScroll: NSEvent {
    weak var target: NSWindow?
    override var type: NSEvent.EventType { .scrollWheel }
    override var window: NSWindow? { target }
    override var locationInWindow: NSPoint { CGPoint(x: 400, y: 300) }
    override var modifierFlags: NSEvent.ModifierFlags { .control }
    override var scrollingDeltaY: CGFloat { 1 }
    override var hasPreciseScrollingDeltas: Bool { false }
}

@main
enum InputTests {
    @MainActor static func main() {
        _ = TestApp.shared
        let rect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = TestWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let view = CanvasView(frame: rect)
        window.contentView = view
        let video = VideoCapture(), control = Controller()
        UserDefaults.standard.set(false, forKey: "windowsHelper")
        UserDefaults.standard.set(false, forKey: "viewOnly")
        UserDefaults.standard.set(false, forKey: "swapCommandControl")
        let input = InputRouter(video: video, control: control)
        input.canvas = view
        let center = CGPoint(x: 400, y: 300)
        let bar = CGPoint(x: 400, y: 550)
        func tick() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.09)) }
        func mouse(_ position: NSPoint, _ type: NSEvent.EventType = .mouseMoved,
                   flags: NSEvent.ModifierFlags = []) {
            window.pointer = position
            let event = NSEvent.mouseEvent(with: type, location: position, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 0)!
            _ = input.consume(event)
        }
        func key(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = [],
                 code: UInt16 = 53, repeated: Bool = false) {
            let event = NSEvent.keyEvent(with: type, location: window.pointer, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: repeated, keyCode: code)!
            precondition(input.consume(event))
        }
        func escape() {
            key(.keyDown)
            key(.keyUp)
        }
        precondition(view.visibleRect.contains(center))
        precondition(!input.panelOpen)
        input.autoEnter = true
        input.autoRelease = true
        input.relative = true
        tick()
        precondition(!input.active)
        for _ in 0..<3 {
            let count = control.releases
            mouse(bar)
            mouse(center)
            precondition(input.active)
            mouse(bar)
            precondition(!input.active && control.releases == count + 1)
        }

        mouse(center)
        precondition(input.active)
        escape()
        precondition(!input.active)
        mouse(CGPoint(x: 410, y: 320))
        mouse(center)
        tick()
        precondition(!input.active)
        mouse(bar)
        mouse(center)
        precondition(input.active)
        // Ctrl+Shift+Esc stays remote, including a repeat after the modifiers
        // were released. A new bare Esc still hands control back immediately.
        key(.keyDown, [.control, .shift])
        key(.flagsChanged, .control, code: 56)
        key(.flagsChanged, code: 59)
        key(.keyDown, repeated: true)
        key(.keyUp)
        precondition(input.active && control.sent == [
            .keyboard([3, 0, 0x29, 0, 0, 0, 0, 0]), .keyboard([1, 0, 0x29, 0, 0, 0, 0, 0]),
            .keyboard([0, 0, 0x29, 0, 0, 0, 0, 0]), .keysUp
        ])
        control.sent.removeAll()
        key(.keyDown, [.capsLock, .function])
        key(.keyDown, repeated: true)
        key(.keyUp)
        precondition(!input.active && control.sent.isEmpty)
        mouse(bar)

        // No flagsChanged was received while the pointer was outside.
        mouse(center, flags: .shift)
        mouse(center, .leftMouseDown, flags: .shift)
        mouse(center, .leftMouseUp, flags: .shift)
        key(.flagsChanged, code: 56)
        let scroll = TestScroll()
        scroll.target = window
        precondition(input.consume(scroll) && input.consume(scroll))
        key(.flagsChanged, code: 59)
        precondition(control.sent == [
            .keyboard([2, 0, 0, 0, 0, 0, 0, 0]), .relative(0, 0, buttons: 1), .relative(0, 0), .keysUp,
            .keyboard([1, 0, 0, 0, 0, 0, 0, 0]), .relative(0, 0, wheel: 1), .relative(0, 0, wheel: 1), .keysUp
        ])
        control.sent.removeAll()
        mouse(bar)

        input.autoEnter = false
        mouse(center)
        precondition(!input.active)
        mouse(center, .leftMouseDown)
        mouse(center, .leftMouseUp)
        precondition(input.active && control.sent.isEmpty)
        mouse(bar)
        precondition(!input.active)
        input.autoEnter = true

        video.state = .stalled
        mouse(center)
        precondition(!input.active)
        video.state = .live
        mouse(bar)
        input.panelOpen = true
        mouse(center)
        precondition(!input.active)
        input.panelOpen = false
        mouse(bar)

        // On this 800 x 450 preview the left guard ends at x=64. Re-entry
        // requires crossing x=72. In the margin, clicks must not take control.
        input.guardEdge = .left
        input.margin = 8
        let margin = CGPoint(x: 50, y: 300)
        let near = CGPoint(x: 67, y: 300)
        mouse(margin)
        mouse(margin, .leftMouseDown)
        mouse(margin, .leftMouseUp)
        precondition(!input.active && control.sent.isEmpty)
        mouse(near)
        precondition(!input.active)
        mouse(center)
        mouse(near)
        precondition(input.active)
        mouse(margin)
        precondition(!input.active)
        mouse(near)
        precondition(!input.active)
        mouse(CGPoint(x: 790, y: 300))
        precondition(input.active)
        window.pointer = margin
        tick()
        precondition(!input.active)
        input.guardEdge = .off
        mouse(margin)
        precondition(input.active)
        mouse(bar)
        input.guardEdge = .all
        input.autoRelease = false
        precondition(input.protectedEdge == .off)
        input.autoRelease = true

        // A timer can release after a fast exit, but cannot initiate control.
        for outside in [CGPoint(x: -10, y: 300), CGPoint(x: 840, y: 300),
                        CGPoint(x: 400, y: 60), CGPoint(x: 400, y: 540)] {
            window.pointer = center
            input.begin()
            tick()
            precondition(input.active)
            let count = control.releases
            window.pointer = outside
            tick()
            precondition(!input.active && control.releases == count + 1)
            window.pointer = center
            tick()
            precondition(!input.active && control.releases == count + 1)
        }
        precondition(control.sent.isEmpty)
        // The observed 1080p viewport has a 1% left guard. Entering with
        // a visible pointer must send no absolute report or click.
        video.supportsArrow = true
        input.followPointer = false
        input.findOnEntry = true
        input.guardEdge = .left
        input.margin = 1
        video.arrow = ArrowSample(x: 875, timestamp: ProcessInfo.processInfo.systemUptime)
        mouse(CGPoint(x: 20, y: 300))
        precondition(input.active && !input.finding && control.sent.isEmpty)
        mouse(CGPoint(x: 6, y: 300))
        precondition(!input.active)
        video.arrow = ArrowSample(x: 23, timestamp: ProcessInfo.processInfo.systemUptime)
        mouse(center)
        tick()
        precondition(input.active && !input.finding && control.sent.isEmpty)
        mouse(bar)

        // Unseen pointer: wait for a fresh frame. Never send clicks or keys
        // while finding, stop on a sighting, exit, timeout or Esc.
        video.arrow = nil
        mouse(center)
        precondition(input.active && input.finding)
        mouse(center, .leftMouseDown)
        mouse(center, .leftMouseUp)
        tick()
        precondition(control.sent.isEmpty)
        tick()
        tick()
        precondition(!control.sent.isEmpty && control.sent.allSatisfy { $0 == .relative(48, 0) })
        let pulses = control.sent.count
        video.arrow = ArrowSample(x: 121, timestamp: ProcessInfo.processInfo.systemUptime)
        tick()
        precondition(input.active && !input.finding && control.sent.count == pulses)
        mouse(bar)
        video.arrow = nil
        mouse(center)
        escape()
        tick()
        tick()
        precondition(!input.active && !input.finding && control.sent.count == pulses)
        mouse(bar)
        mouse(center)
        mouse(bar)
        tick()
        tick()
        precondition(!input.active && !input.finding && control.sent.count == pulses)
        mouse(center)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        precondition(!input.active && input.findFailed && control.sent.count <= pulses + 28)
        let stopped = control.sent.count
        mouse(bar)
        mouse(center)
        tick()
        tick()
        precondition(!input.active && control.sent.count == stopped)
        mouse(bar)
        video.arrow = ArrowSample(x: 875, timestamp: ProcessInfo.processInfo.systemUptime)
        mouse(center)
        precondition(input.active && !input.findFailed)
        mouse(bar)
        control.sent.removeAll()

        // At 0.1% of 800 points, x=1 is inside the control zone but still
        // short of the entry threshold. Moving to x=2 must acquire the feed.
        input.followPointer = true
        input.margin = 0.1
        precondition(input.following)
        precondition(abs(input.protection(in: rect).control.minX - 0.8) < 0.001)
        let edge = CGPoint(x: 0, y: 300)
        let inside = CGPoint(x: 1, y: 300)
        mouse(edge)
        mouse(inside)
        precondition(!input.active)
        video.arrow = ArrowSample(x: 5, y: 540, timestamp: ProcessInfo.processInfo.systemUptime)
        mouse(CGPoint(x: 2, y: 300))
        precondition(input.active && !input.finding)
        video.arrow = ArrowSample(x: 5, y: 540, timestamp: ProcessInfo.processInfo.systemUptime)
        mouse(CGPoint(x: 380, y: 220))
        tick()
        for axis in [2, 3] {
            precondition(control.sent.contains {
                $0.command == 5 && $0.payload.count == 5 && Int8(bitPattern: $0.payload[axis]) > 0
            })
        }
        mouse(inside)
        precondition(input.active)
        let priorReleases = control.releases
        mouse(edge)
        precondition(!input.active && control.releases == priorReleases + 1)
        precondition(control.sent.allSatisfy { packet in
            packet.command == 5 && packet.payload.count == 5 && packet.payload[0] == 1
                && packet.payload[1] == 0 && packet.payload[4] == 0
        })
        let reportsAtExit = control.sent.count
        window.pointer = center
        video.arrow = ArrowSample(x: 1500, y: 200, timestamp: ProcessInfo.processInfo.systemUptime)
        tick()
        tick()
        precondition(!input.active && control.sent.count == reportsAtExit && control.releases == priorReleases + 1)
        control.sent.removeAll()

        // Mirror the Windows responder's 16-byte payload, including the random
        // session and sequence from each request. No helper calls bypass the router.
        func request(_ op: HelperFrame.Op, buttons: UInt8 = 0) -> [UInt8] {
            let packet = control.sent.last!
            let data = packet.payload
            precondition(packet.command == Packet.helperCommand && data.count == 16)
            precondition(data.prefix(4).elementsEqual([0x4a, 0x51, 1, op.rawValue]))
            precondition(data[14] == buttons && data[15] == 0)
            return data
        }
        func acknowledge(_ data: [UInt8]) -> [UInt8] {
            var reply = data
            reply[3] |= 0x80
            reply[14] = 0
            reply[15] = 0
            return reply
        }
        input.useHelper = true
        video.arrow = nil
        mouse(center)
        precondition(!input.active && !input.canBegin && control.sent.count == 1)
        var probe = acknowledge(request(.probe))
        probe[10..<14] = [0x80, 0x07, 0x38, 0x04] // 1920 x 1080, little endian
        var stale = probe
        stale[4] ^= 1
        control.helperData.send(stale)
        control.helperData.send(Array(probe.dropLast()))
        precondition(!input.canBegin)
        control.helperData.send(probe)
        precondition(input.canBegin && input.protectedEdge == .off && !input.following)
        mouse(bar)
        mouse(center)
        let start = request(.begin)
        precondition(input.active && !input.finding && !input.helper.confirmed)
        precondition(start[8..<14].elementsEqual([0, 0, 0, 8, 0, 8]))
        var wrongPoint = acknowledge(start)
        wrongPoint[10] ^= 1
        control.helperData.send(wrongPoint)
        mouse(center, .leftMouseDown, flags: .shift)
        mouse(center, .leftMouseUp, flags: .shift)
        precondition(!input.helper.confirmed && control.sent.count == 2)
        control.helperData.send(acknowledge(start))
        precondition(input.helper.confirmed)

        // The leftmost video pixel is reachable. Dragging one point beyond it
        // must end this session immediately, even if the button is still down.
        mouse(edge)
        let atEdge = request(.motion)
        precondition(atEdge[8..<14].elementsEqual([1, 0, 0, 0, 0, 8]))
        mouse(edge, .leftMouseDown, flags: .shift)
        precondition(control.sent[3] == .keyboard([2, 0, 0, 0, 0, 0, 0, 0]))
        let down = request(.action, buttons: 1)
        control.helperData.send(acknowledge(down))
        mouse(CGPoint(x: 200, y: 300), .leftMouseDragged)
        let drag = request(.motion, buttons: 1)
        precondition(drag[8..<14].elementsEqual([3, 0, 0, 4, 0, 8]))
        let outside = CGPoint(x: -1, y: 300)
        mouse(outside, .leftMouseDragged)
        let end = request(.end)
        precondition(!input.active && !input.helper.running && end[4..<8] == start[4..<8])
        precondition(end[8] == 4 && control.sent.count == 7)
        mouse(outside, .leftMouseUp)
        precondition(control.sent.count == 7)
        control.sent.removeAll()

        // A normal key must not terminate helper control or cause a hardware
        // mouse report. Re-entry must start clean even if key-up was outside.
        mouse(center)
        let typing = request(.begin)
        control.helperData.send(acknowledge(typing))
        key(.keyDown, code: 0)  // ANSI A
        key(.keyDown, code: 0, repeated: true)
        key(.keyUp, code: 0)
        precondition(control.sent.dropFirst().elementsEqual([
            .keyboard([0, 0, 4, 0, 0, 0, 0, 0]), .keysUp
        ]))
        mouse(edge)
        let afterTyping = request(.motion)
        precondition(input.active && input.helper.confirmed &&
                     afterTyping[4..<8] == typing[4..<8] && afterTyping[8] == 1)
        key(.keyDown, .control, code: 8) // Control+C held while leaving
        precondition(control.sent.last == .keyboard([1, 0, 6, 0, 0, 0, 0, 0]))
        mouse(outside)
        precondition(!input.active && request(.end)[4..<8] == typing[4..<8])
        control.sent.removeAll()
        mouse(center)
        let fresh = request(.begin)
        precondition(fresh[4..<8] != typing[4..<8])
        control.helperData.send(acknowledge(fresh))
        key(.keyDown, code: 0)
        key(.keyUp, code: 0)
        precondition(control.sent.dropFirst().elementsEqual([
            .keyboard([0, 0, 4, 0, 0, 0, 0, 0]), .keysUp
        ]))
        mouse(bar)
        precondition(!input.active && request(.end)[4..<8] == fresh[4..<8])
        control.sent.removeAll()

        // An unanswered heartbeat stops the drag and never implicitly routes
        // an input to the hardware mouse. A late response cannot restore it.
        mouse(center)
        let retry = acknowledge(request(.begin))
        control.helperData.send(retry)
        mouse(center, .leftMouseDown)
        let unanswered = acknowledge(request(.action, buttons: 1))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.7))
        precondition(!input.active && !input.canBegin && !input.helper.running)
        precondition(control.sent.contains {
            $0.command == Packet.helperCommand && $0.payload.count == 16 &&
            $0.payload[3] == HelperFrame.Op.end.rawValue && $0.payload[4..<8] == retry[4..<8]
        })
        control.helperData.send(unanswered)
        mouse(center, .leftMouseUp)
        mouse(bar)
        mouse(center)
        precondition(!input.active && control.sent.allSatisfy { $0.command == Packet.helperCommand })
        input.useHelper = false
        control.sent.removeAll()
        mouse(bar)
        video.arrow = ArrowSample(x: 875, timestamp: ProcessInfo.processInfo.systemUptime)
        mouse(center)
        mouse(center, .leftMouseDown)
        mouse(center, .leftMouseUp)
        precondition(input.active && control.sent == [.relative(0, 0, buttons: 1), .relative(0, 0)])
        mouse(bar)
        control.sent.removeAll()

        input.relative = false
        precondition(input.protectedEdge == .off)
        input.aspect = .laptop
        window.pointer = center
        input.begin()
        precondition(control.sent == [.absolute(Pixel(x: 2048, y: 2048), buttons: 0)])
        window.pointer = CGPoint(x: 10, y: 300)
        tick()
        precondition(!input.active)
        input.autoRelease = false
        window.pointer = center
        input.begin()
        window.pointer = CGPoint(x: 820, y: 300)
        tick()
        precondition(input.active)
        video.state = .stalled
        precondition(!input.active)
        video.state = .live
        input.autoRelease = true
        input.relative = false
        mouse(bar)
        mouse(center)
        precondition(input.active)
        input.suspend()
        precondition(!input.active && !input.canBegin)
        control.sent.removeAll()
        mouse(center)
        input.chord(5, 0x4c)
        precondition(control.sent.isEmpty)
        input.resume()
        precondition(!input.active && input.canBegin)
        mouse(center)
        precondition(input.active)
        video.deviceID = ""
        video.deviceID = "capture-A"
        precondition(!input.viewOnly)
        video.deviceID = "capture-B"
        precondition(input.viewOnly && !input.active && !input.canBegin)
        control.sent.removeAll()
        input.begin()
        mouse(center)
        mouse(center, .leftMouseDown)
        mouse(center, .leftMouseUp)
        input.chord(3, 0x29)
        input.crossScreen(.right)
        precondition(control.sent.isEmpty && !input.active)
        input.setViewOnly(false)
        precondition(!input.active && input.canBegin)
        mouse(center)
        precondition(input.active)
        input.setViewOnly(true)
        precondition(!input.active)
        input.setViewOnly(false)
        print("Input boundary tests passed")
    }
}
