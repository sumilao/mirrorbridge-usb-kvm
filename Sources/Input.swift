import SwiftUI
import AVFoundation
import Combine

/// A local AppKit monitor is scoped to this application's active preview window.
/// No system event taps, accessibility grants, or background keyboard hooks.
final class InputRouter: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var viewOnly = UserDefaults.standard.bool(forKey: "viewOnly")
    private var pairedVideo: String?
    private var suspended = false
    var allowsInput: Bool { !viewOnly && !suspended }

    func setViewOnly(_ value: Bool) {
        guard value != viewOnly else { return }
        if value { cancelInput() }
        else { pairedVideo = video.deviceID }
        viewOnly = value
        UserDefaults.standard.set(value, forKey: "viewOnly")
    }

    func cancelInput() {
        probeID += 1
        testingSeam = false
        probeResult = ""
        release()
        helper.finish()
        // Also interrupt a queued toolbar shortcut or a delayed pointer test.
        control.release()
    }

    func suspend() {
        suspended = true
        cancelInput()
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        helper.refresh()
        objectWillChange.send()
    }
    @Published var aspect = DesktopAspect(rawValue: UserDefaults.standard.string(forKey: "desktopRatio") ?? "") ?? .laptop {
        didSet { UserDefaults.standard.set(aspect.rawValue, forKey: "desktopRatio") }
    }
    @Published var relative = (UserDefaults.standard.object(forKey: "relative") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(relative, forKey: "relative") }
    }
    static let defaultSpeed = 1.6
    static let speedRange = 0.3...4.0
    @Published var speed = (UserDefaults.standard.object(forKey: "mouseSpeed") as? Double) ?? InputRouter.defaultSpeed {
        didSet { UserDefaults.standard.set(speed, forKey: "mouseSpeed") }
    }
    @Published var autoRelease = (UserDefaults.standard.object(forKey: "autoReleaseOnExit") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoRelease, forKey: "autoReleaseOnExit") }
    }
    @Published var autoEnter = (UserDefaults.standard.object(forKey: "autoEnter") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoEnter, forKey: "autoEnter") }
    }
    @Published var guardEdge = GuardEdge(rawValue: UserDefaults.standard.string(forKey: "guardEdge") ?? "") ?? .left {
        didSet { UserDefaults.standard.set(guardEdge.rawValue, forKey: "guardEdge") }
    }
    @Published var margin = (UserDefaults.standard.object(forKey: "guardPercent") as? Double) ?? 0.1 {
        didSet { UserDefaults.standard.set(margin, forKey: "guardPercent") }
    }
    let helper: WindowsHelper
    @Published var useHelper = UserDefaults.standard.bool(forKey: "windowsHelper") {
        didSet {
            guard oldValue != useHelper else { return }
            release(pauseHover: true)
            helper.enabled = useHelper
            UserDefaults.standard.set(useHelper, forKey: "windowsHelper")
        }
    }
    var canBegin: Bool { allowsInput && control.usable && (!useHelper || (helper.ready && !helper.testing)) }
    var protectedEdge: GuardEdge { !useHelper && relative && autoRelease ? guardEdge : .off }
    // Hovering must never put the user into the locked-pointer mode.
    var hoverEnabled: Bool { (useHelper || autoRelease) && autoEnter }
    @Published private(set) var waitingForExit = false
    var panelOpen = false {
        didSet {
            if !panelOpen {
                if helper.testing { helper.finish() }
                probeID += 1
                testingSeam = false
                probeResult = ""
            }
        }
    }
    @Published private(set) var testingSeam = false
    @Published private(set) var probeResult = ""
    private var probeID = 0
    var pointerAspect: DesktopAspect { (relative || useHelper) ? .full : aspect }
    @Published private(set) var lastDirection: ScreenDirection?
    @Published var swap = UserDefaults.standard.bool(forKey: "swapCommandControl") {
        didSet { UserDefaults.standard.set(swap, forKey: "swapCommandControl") }
    }
    let settingsRequested = PassthroughSubject<Void, Never>()
    private var keyboard = Keyboard()
    private var buttons: UInt8 = 0
    private var scroll = 0.0
    private var motion = RelativeMotion()
    private var seam = LeftSeam()
    private var lastCrossing: TimeInterval = 0
    @Published var followPointer = (UserDefaults.standard.object(forKey: "followPointer") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(followPointer, forKey: "followPointer") }
    }
    var following: Bool { visionEnabled && followPointer }
    var marginLabel: String { String(format: "%.1f%%", margin) }
    private var follower = PointerFollower()
    private var resumeFollow: TimeInterval = 0
    var visionEnabled: Bool { protectedEdge == .left && video.supportsArrow }
    @Published var findOnEntry = (UserDefaults.standard.object(forKey: "findOnEntry") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(findOnEntry, forKey: "findOnEntry") }
    }
    @Published private(set) var finding = false
    @Published private(set) var findFailed = false
    private var findStarted: TimeInterval = 0
    private var findPulses = 0
    private var nextPulse: TimeInterval = 0
    private var ignoreLeftUntil: TimeInterval = 0
    private var seamThreshold: CGFloat { video.size.width * margin / 100 }
    private var exitTimer: Timer?
    private var locked = false
    private var cursorHidden = false
    private var previousCursor: CGPoint?
    private var monitor: Any?
    private var subscriptions = Set<AnyCancellable>()
    private var swallowEscapeUp = false
    private var consumeUps: UInt8 = 0
    private let video: VideoCapture
    private let control: Controller
    weak var canvas: CanvasView?

    init(video: VideoCapture, control: Controller) {
        self.video = video
        self.control = control
        helper = WindowsHelper(control: control)
        helper.onLost = { [weak self] in self?.release(pauseHover: true) }
        helper.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        helper.enabled = useHelper
        let center = NotificationCenter.default
        for name in [NSApplication.willResignActiveNotification, NSWindow.didResignKeyNotification,
                     NSWindow.willMiniaturizeNotification, NSWindow.willCloseNotification,
                     NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            center.publisher(for: name).sink { [weak self] note in
                guard let self else { return }
                if let window = note.object as? NSWindow, window !== self.canvas?.window { return }
                self.release()
            }.store(in: &subscriptions)
        }
        video.$deviceID.removeDuplicates().sink { [weak self] id in
            guard let self, !id.isEmpty else { return }
            // A different video feed does not imply a different keyboard cable.
            if let old = self.pairedVideo, old != id { self.setViewOnly(true) }
            else if self.pairedVideo == nil { self.pairedVideo = id }
        }.store(in: &subscriptions)
        video.$state.sink { [weak self] state in
            if state != .live {
                self?.release()
                if self?.helper.testing == true { self?.helper.finish() }
            }
        }.store(in: &subscriptions)
        control.$state.sink { [weak self] state in
            if state != .ready { self?.release() }
        }.store(in: &subscriptions)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
            .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel
        ]) { [weak self] event in
            if self?.consume(event) == true { return nil }
            return event
        }
    }

    deinit {
        exitTimer?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func protection(in bounds: CGRect) -> EdgeProtection {
        let videoFrame = Pixel.region(inside: bounds, video: video.size, aspect: pointerAspect)
        return EdgeProtection(frame: videoFrame, edge: protectedEdge, percent: margin)
    }

    private func isInside(_ view: NSView, _ location: NSPoint, entering: Bool = false) -> Bool {
        let zone = protection(in: view.bounds)
        let area = entering ? zone.entry : zone.control
        return area.contains(location) && view.visibleRect.contains(location)
    }

    // Only on an explicit hover transition into this 1080p right-hand feed.
    // Never send an absolute report: it would put the pointer on the primary.
    // An unrecognized shape can also mean a text cursor. Allow a quiet period,
    // limit the sweep and do not repeat a failed attempt on every movement.
    private func startEntryCheck() {
        guard visionEnabled, findOnEntry else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let arrow = video.arrow {
            if now - arrow.timestamp < 0.20 {
                findFailed = false
                if arrow.x <= seamThreshold + 5 { ignoreLeftUntil = now + 0.14 }
                return
            }
            // A pointer changing shape over content is common. Do not sweep
            // after a recent sighting away from the left seam.
            if arrow.x > max(128, seamThreshold + 32), now - arrow.timestamp < 2 { return }
        }
        if findFailed {
            release(pauseHover: true)
            return
        }
        finding = true
        if CommandLine.arguments.contains("--diagnostics") { NSLog("副屏接管前检查箭头") }
        findPulses = 0
        findStarted = now
        nextPulse = now + 0.14
    }

    private func checkEntry() {
        let now = ProcessInfo.processInfo.systemUptime
        if let arrow = video.arrow, arrow.timestamp >= findStarted, now - arrow.timestamp < 0.12 {
            finding = false
            ignoreLeftUntil = now + 0.12
            if findPulses > 0 { resumeFollow = now + 0.095 }
            if CommandLine.arguments.contains("--diagnostics") { NSLog("副屏箭头已确认，向右移动 %d 次", findPulses) }
            return
        }
        guard now >= nextPulse else { return }
        guard findPulses < 28, now - findStarted < 1.28 else {
            findFailed = true
            release(pauseHover: true)
            return
        }
        control.send(.relative(48, 0))
        findPulses += 1
        nextPulse = now + (findPulses == 28 ? 0.12 : 0.024)
    }

    /// A fast movement can leave the window without another local mouseMoved event.
    /// After Esc we watch only for an exit, never reacquire from a timer.
    private func verifyPointer() {
        guard exitTimer != nil else { return }
        if let view = canvas, let window = view.window, window.isKeyWindow, NSApp.isActive,
           isInside(view, view.convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            if active && useHelper {
                let p = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if let point = Pixel.map(p, inside: view.bounds, video: video.size) {
                    helper.move(point, buttons: buttons)
                }
                return
            }
            if active && finding { checkEntry(); return }
            if active && following {
                follow(view.convert(window.mouseLocationOutsideOfEventStream, from: nil), in: view)
                return
            }
            if active && visionEnabled && seam.reached(video.arrow, threshold: seamThreshold,
                                                        now: ProcessInfo.processInfo.systemUptime) {
                leaveAtSeam(view, window)
            }
            return
        }
        release()
    }

    private func follow(_ position: CGPoint, in view: CanvasView) {
        let now = ProcessInfo.processInfo.systemUptime
        // The green frame controls handoff only. Mapping it to the whole
        // desktop instead would stretch the coordinate system at the left seam.
        let area = Pixel.region(inside: view.bounds, video: video.size)
        guard now >= resumeFollow,
              let target = PointerFollower.target(position, frame: area, video: video.size),
              let (dx, dy) = follower.step(target: target, sample: video.arrow,
                                           now: now, left: seamThreshold) else { return }
        control.send(.relative(dx, dy, buttons: buttons), motion: true)
    }

    private func leaveAtSeam(_ view: CanvasView, _ window: NSWindow) {
        // Hand the pointer back at the physical left edge. Without this step a
        // hidden local pointer in mid-window would immediately take over again.
        let area = Pixel.region(inside: view.bounds, video: video.size)
        let pos = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let outside = NSPoint(x: area.minX - 1, y: pos.y)
        let point = window.convertPoint(toScreen: view.convert(outside, to: nil))
        release(pauseHover: true)
        if let screen = NSScreen.screens.first, NSApp.isActive, window.isKeyWindow {
            CGWarpMouseCursorPosition(CGPoint(x: point.x, y: screen.frame.maxY - point.y))
        }
        if CommandLine.arguments.contains("--diagnostics") { NSLog("副屏左边缘已释放") }
    }

    private func stopWatchingExit() {
        exitTimer?.invalidate()
        exitTimer = nil
        if waitingForExit { waitingForExit = false }
    }

    func begin(hoverAt entry: NSPoint? = nil) {
        guard allowsInput, !active, !panelOpen, video.state == .live, let view = canvas, let window = view.window,
              window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil else { return }
        if let entry {
            guard hoverEnabled, !waitingForExit, control.usable, isInside(view, entry, entering: true),
                  isInside(view, view.convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
        }
        guard canBegin else {
            if entry == nil { settingsRequested.send() }
            return
        }
        stopWatchingExit()
        keyboard.reset()
        keyboard.swapCommandControl = swap
        window.makeFirstResponder(view)
        buttons = 0
        motion = RelativeMotion()
        seam = LeftSeam()
        follower = PointerFollower()
        resumeFollow = 0
        scroll = 0
        let pin = !useHelper && relative && !autoRelease
        let current = window.mouseLocationOutsideOfEventStream
        // The toolbar button starts outside the video. Enter through the center once.
        // A click in the video keeps the Mac pointer exactly where the user put it.
        let outside = !isInside(view, view.convert(current, from: nil))
        let centerPointer = entry == nil && (pin || outside)
        if centerPointer {
            let center = window.convertPoint(toScreen: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
            if let screen = NSScreen.screens.first {
                if pin {
                    let point = NSEvent.mouseLocation
                    previousCursor = CGPoint(x: point.x, y: screen.frame.maxY - point.y)
                }
                CGWarpMouseCursorPosition(CGPoint(x: center.x, y: screen.frame.maxY - center.y))
            }
        }
        if useHelper {
            let location = entry ?? (centerPointer ? NSPoint(x: view.bounds.midX, y: view.bounds.midY)
                                                    : view.convert(current, from: nil))
            guard let point = Pixel.map(location, inside: view.bounds, video: video.size) else { return }
            helper.begin(point)
            guard helper.running else { return }
            NSCursor.hide()
            cursorHidden = true
        } else if relative {
            locked = pin && CGAssociateMouseAndMouseCursorPosition(0) == .success
            // Windows alone knows the cursor position on the extended desktop.
            // Keep a single cursor, including during drags and cursor-rect changes.
            NSCursor.hide()
            cursorHidden = true
        } else {
            let location = entry ?? (centerPointer ? NSPoint(x: view.bounds.midX, y: view.bounds.midY)
                                                    : view.convert(current, from: nil))
            if let point = Pixel.map(location, inside: view.bounds, video: video.size, aspect: aspect) {
                control.send(.absolute(point, buttons: 0), motion: true)
            }
        }
        active = true
        ignoreLeftUntil = 0
        // If the OS declines pointer locking, always release on exit so the
        // local pointer can never travel invisibly beyond the control area.
        if useHelper || autoRelease || (relative && !locked) {
            let timer = Timer(timeInterval: (following || useHelper) ? 1.0 / 120.0 : 1.0 / 30.0, repeats: true) { [weak self] _ in self?.verifyPointer() }
            RunLoop.main.add(timer, forMode: .common)
            exitTimer = timer
        }
        if entry != nil || (centerPointer && hoverEnabled) { startEntryCheck() }
        else { findFailed = false }
        guard active else { return }
        if CommandLine.arguments.contains("--diagnostics") {
            NSLog(entry == nil ? "手动接管" : "移入画面自动接管")
        }
    }

    func release(pauseHover: Bool = false) {
        if pauseHover && active && hoverEnabled && exitTimer != nil {
            waitingForExit = true
        } else {
            stopWatchingExit()
        }
        guard active else { return }
        if locked {
            CGAssociateMouseAndMouseCursorPosition(1)
            if NSApp.isActive, let previousCursor { CGWarpMouseCursorPosition(previousCursor) }
            locked = false
        }
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
        previousCursor = nil
        if finding { finding = false }
        motion = RelativeMotion()
        keyboard.reset()
        consumeUps |= buttons
        buttons = 0
        if helper.running { helper.finish() } else { control.release() }
        active = false
        if CommandLine.arguments.contains("--diagnostics") { NSLog("控制已释放") }
    }

    /// Use the same controller as real input. Targets are preview points with
    /// a nonzero origin, so this test includes the AppKit-to-video transform.
    func testFollow() {
        guard allowsInput, panelOpen, !active, !testingSeam, following, control.usable, video.state == .live else { return }
        probeID += 1
        let token = probeID
        let frame = CGRect(x: 20, y: 50, width: 1280, height: 720)
        let left = seamThreshold
        let aims = [CGPoint(x: 660,y: 410), CGPoint(x: 916,y: 320), CGPoint(x: 404,y: 500),
                    CGPoint(x: frame.minX + (left + 3) * frame.width / video.size.width,y: 410),
                    CGPoint(x: 660,y: 410)]
        var path = PointerFollower()
        var i = 0
        var worst = 0
        var stamp = ProcessInfo.processInfo.systemUptime
        let diagnostic = CommandLine.arguments.contains("--diagnostics")
        var observed = -Double.infinity
        testingSeam = true
        func finish(_ message: String) {
            probeResult = message
            testingSeam = false
            if CommandLine.arguments.contains("--diagnostics") { NSLog("跟随测试 %@", message) }
        }
        func step() {
            guard token == probeID else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // Two continuous sweeps exercise tracking while the target is moving.
            // Use abrupt changes for entry, the left seam and the return to center.
            let travel: TimeInterval = (i == 1 || i == 2) ? 0.5 : 0
            let elapsed = now - stamp
            var point = aims[i]
            if elapsed < travel {
                let from = aims[i-1]
                point.x = from.x + (point.x - from.x) * elapsed / travel
                point.y = from.y + (point.y - from.y) * elapsed / travel
            }
            guard !active, panelOpen, following, control.usable, video.state == .live, left == seamThreshold,
                  let target = PointerFollower.target(point, frame: frame, video: video.size)
            else { finish("测试已取消"); return }
            guard let seen = video.arrow, now - seen.timestamp < 0.15 else { finish("未看见箭头，已停止"); return }
            let move = path.step(target: target, sample: seen, now: now, left: left)
            if let (dx, dy) = move {
                control.send(.relative(dx, dy), motion: true)
            }
            if diagnostic && (observed != seen.timestamp || move != nil) {
                NSLog("probe %d %.0f %.0f %.0f %.0f %.0f %.0f %d %d", i+1, elapsed*1000,
                      target.x, target.y, (seen.timestamp-stamp)*1000, seen.x, seen.y, move?.0 ?? 0, move?.1 ?? 0)
                observed = seen.timestamp
            }
            if (path.aligned && elapsed - travel > 0.14) || elapsed - travel > 1.40 {
                let error = Int(max(abs(seen.x - target.x), abs(seen.y - target.y)))
                if CommandLine.arguments.contains("--diagnostics") {
                    NSLog("跟随测试 %d 目标 %.0f,%.0f 实际 %.0f,%.0f 终点校准 %.0f ms",
                          i+1, target.x, target.y, seen.x, seen.y, (elapsed-travel)*1000)
                }
                worst = max(worst, error)
                i += 1
                if i == aims.count { finish("最大偏差 \(worst) 像素"); return }
                stamp = now
                path = PointerFollower()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.009) { step() }
        }
        probeResult = "仅移动，不点击"
        step()
    }

    /// Explicit, mouse-only diagnostic. Stop immediately on loss of visual feedback.
    func testLeftSeam() {
        guard allowsInput else { return }
        guard panelOpen, !active, !testingSeam, visionEnabled, control.usable, video.state == .live else { return }
        probeID += 1
        let token = probeID
        let start = ProcessInfo.processInfo.systemUptime
        let target = seamThreshold
        var limiter = LeftSeam()
        var travel = RelativeMotion()
        var reachedAt: TimeInterval?
        var initialX: CGFloat?
        testingSeam = true
        probeResult = "检测箭头…"
        func finish(_ message: String) {
            probeResult = message
            testingSeam = false
            if CommandLine.arguments.contains("--diagnostics") { NSLog("左边缘测试 %@", message) }
        }
        func step() {
            guard probeID == token else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard !active, panelOpen, control.usable, video.state == .live,
                  visionEnabled, target == seamThreshold else { finish("测试已取消"); return }
            guard let seen = video.arrow, now - seen.timestamp < 0.11 else {
                finish("未看见白色箭头，已停止")
                return
            }
            if initialX == nil { initialX = seen.x }
            if let reachedAt {
                if now - reachedAt > 0.18 {
                    finish("箭头距左侧 \(Int(initialX ?? 0)) → \(Int(seen.x)) 像素")
                    return
                }
            } else if now - start > 4 {
                finish("已停止，未到达保护线")
                return
            } else if let dx = limiter.limit(-14, speed: speed, sample: seen, threshold: target, now: now) {
                for packet in travel.packets(dx: dx, dy: 0, speed: speed, buttons: 0) {
                    control.send(packet, motion: true)
                }
            } else {
                reachedAt = now
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { step() }
        }
        step()
    }

    func crossScreen(_ direction: ScreenDirection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard allowsInput, !useHelper, control.usable, video.state == .live, buttons == 0, now - lastCrossing > 0.35 else { return }
        lastCrossing = now
        findFailed = false
        release()
        relative = true
        lastDirection = direction
        for packet in direction.movement { control.send(packet) }
    }

    func chord(_ mods: UInt8, _ key: UInt8) {
        guard allowsInput, !panelOpen, control.usable, video.state == .live, !helper.testing else { return }
        keyboard.reset()
        control.send(.keyboard([mods, 0, key, 0, 0, 0, 0, 0]))
        control.send(.keysUp)
    }

    func consume(_ event: NSEvent) -> Bool {
        if swallowEscapeUp && (event.type == .keyDown || event.type == .keyUp) && event.keyCode == 53 {
            if event.type == .keyDown && event.isARepeat { return true }
            swallowEscapeUp = false
            if event.type == .keyUp { return true }
        }
        if [.leftMouseDown,.leftMouseUp,.rightMouseDown,.rightMouseUp,.otherMouseDown,.otherMouseUp].contains(event.type),
           (0...2).contains(event.buttonNumber) {
            let mask = UInt8(1 << event.buttonNumber)
            if consumeUps & mask != 0 {
                consumeUps &= ~mask
                if [.leftMouseUp,.rightMouseUp,.otherMouseUp].contains(event.type) { return true }
            }
        }
        guard allowsInput, !panelOpen, let view = canvas, let window = view.window, window.isKeyWindow, NSApp.isActive,
              video.state == .live, event.window === window || (locked && event.window == nil) else { return false }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            let wasFinding = finding
            verifyPointer()
            guard active else { return wasFinding }
            if event.type == .keyDown && event.keyCode == 53 && !event.isARepeat &&
                event.modifierFlags.intersection([.control, .shift, .option, .command]).isEmpty {
                swallowEscapeUp = true
                release(pauseHover: true)
            } else if !wasFinding && (!useHelper || helper.confirmed) {
                for report in keyboard.handle(event) { control.send(.keyboard(report)) }
            }
            return true
        default: break
        }
        let p = view.convert(event.locationInWindow, from: nil)
        let down = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
        let up = [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type)
        // Check the raw position before clamping drags, or a held button would keep
        // control active outside the preview. The serial release clears any held keys.
        if exitTimer != nil && !isInside(view, p) {
            let wasDragging = buttons != 0
            release()
            return wasDragging
        }
        if finding { return true }
        if !active && event.type == .mouseMoved {
            // Consume the crossing only. Never forward the approach delta or synthesize a click.
            guard hoverEnabled, canBegin, !waitingForExit, NSEvent.pressedMouseButtons == 0 else { return false }
            begin(hoverAt: p)
            return active
        }
        let point = Pixel.map(p, inside: view.bounds, video: video.size, aspect: pointerAspect, clamp: buttons != 0 || locked)
        guard let point else {
            // Toolbar controls handle their own clicks. Releasing on their mouseDown
            // would turn “Release” into “Start” before SwiftUI receives mouseUp.
            return false
        }
        if !active {
            // The first click only takes focus. Never click the remote desktop by surprise.
            if event.type == .leftMouseDown && isInside(view, p) {
                begin()
                return true
            }
            return false
        }
        // The first successful placement must be confirmed before processing a click.
        if useHelper && !helper.confirmed { return true }
        var wheel = 0
        if down || up {
            guard (0...2).contains(event.buttonNumber) else { return true }
            let bit = UInt8(1 << event.buttonNumber)
            if up && buttons & bit == 0 { return true }
            if down { buttons |= bit } else { buttons &= ~bit }
        } else if event.type == .scrollWheel {
            guard event.scrollingDeltaY.isFinite else { return true }
            scroll += Double(event.scrollingDeltaY) / (event.hasPreciseScrollingDeltas ? 12 : 1)
            wheel = Int(max(-12, min(12, scroll)))
            scroll = scroll.truncatingRemainder(dividingBy: 1)
            guard wheel != 0 else { return true }
        } else if useHelper {
            helper.move(point, buttons: buttons)
            return true
        } else if following {
            follow(p, in: view)
            return true
        } else if relative {
            let raw = CGVector(dx: event.deltaX, dy: event.deltaY)
            var delta = protection(in: view.bounds).attenuate(raw, at: p)
            if visionEnabled {
                if delta.dx < 0 && ProcessInfo.processInfo.systemUptime < ignoreLeftUntil { delta.dx = 0 }
                guard let dx = seam.limit(delta.dx, speed: speed, sample: video.arrow, threshold: seamThreshold,
                                          now: ProcessInfo.processInfo.systemUptime) else {
                    leaveAtSeam(view, window)
                    return true
                }
                delta.dx = dx
            }
            for packet in motion.packets(dx: delta.dx, dy: delta.dy, speed: speed, buttons: buttons) {
                control.send(packet, motion: true)
            }
            return true
        }
        // Enqueue modifiers before the button or wheel on either transport.
        if (down || up || wheel != 0), let report = keyboard.syncModifiers(event.modifierFlags) {
            control.send(.keyboard(report))
        }
        if useHelper {
            helper.move(point, buttons: buttons, wheel: wheel)
            return true
        }
        let packet: Packet = relative ? .relative(0, 0, buttons: buttons, wheel: wheel)
                                       : .absolute(point, buttons: buttons, wheel: wheel)
        control.send(packet, motion: !down && !up && wheel == 0)
        return true
    }
}

struct Preview: NSViewRepresentable {
    let capture: VideoCapture
    let input: InputRouter
    func makeNSView(context: Context) -> CanvasView {
        let view = CanvasView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.addSublayer(capture.previewLayer)
        view.preview = capture.previewLayer
        input.canvas = view
        return view
    }
    func updateNSView(_ view: CanvasView, context: Context) { }
}

final class CanvasView: NSView {
    weak var preview: CALayer?
    override var acceptsFirstResponder: Bool { true }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview?.frame = bounds.isEmpty ? .zero : bounds
        CATransaction.commit()
    }
}
