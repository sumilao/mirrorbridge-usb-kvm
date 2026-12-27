import AppKit
import AVFoundation
import CoreImage
import Combine

/// UI-facing state is on the main thread. All capture operations, including startRunning,
/// run on one serial queue, separate from the event loop that forwards key and mouse events.
final class VideoCapture: ObservableObject {
    enum State { case idle, requesting, denied, missing, starting, live, stalled, failed }
    struct Device: Identifiable, Equatable { let id: String; let name: String }
    struct Format: Identifiable, Equatable {
        let id: String
        let width: Int
        let height: Int
        let rate: Double
        var resolution: String { self == .auto ? "自动" : "\(width) × \(height)" }
        var fpsLabel: String { rate.formatted(.number.precision(.fractionLength(0...2))) }
        var name: String { self == .auto ? "自动" : "\(resolution) · \(fpsLabel) fps" }
        static let auto = Format(id: "auto", width: 0, height: 0, rate: 0)
    }

    private(set) var arrow: ArrowSample?
    var supportsArrow: Bool {
        guard let source, size == CGSize(width: 1920, height: 1080) else { return false }
        return source.localizedName == "USB3 Video" || source.modelID.contains("VendorID_13407 ProductID_8497")
    }
    let previewLayer = AVSampleBufferDisplayLayer()
    @Published private(set) var devices: [Device] = []
    @Published private(set) var formats: [Format] = [.auto]
    @Published private(set) var deviceID = ""
    @Published private(set) var formatID = Format.auto.id
    @Published private(set) var size: CGSize = .zero
    @Published private(set) var fps: Double = 0
    @Published private(set) var receivedPixels = ""
    var automaticName: String {
        automaticMode()?.option.name ?? "由系统选择"
    }
    @Published private(set) var state: State = .idle
    @Published private(set) var notice = ""
    @Published private(set) var status = "预览已停止"

    private let queue = DispatchQueue(label: "kvm.capture", qos: .userInteractive)
    private var observers: [NSObjectProtocol] = []
    private var desiredDevice: String?
    private var enabled = false
    private var generation = 0
    private var stream: VideoStream?
    private var source: AVCaptureDevice?
    private var modes: [CaptureMode] = []
    private var requested: CaptureRequest?
    private var verified = false
    private var preferredDevice = ""
    private var preferenceKey: String { "videoFormat." + preferredDevice }
    private var watchdog: Timer?
    private var recovery = StreamRecovery()
    private var recentDrops: [TimeInterval] = []
    private var fallbackForError = false
    private var recoveryLevel: Int { max(recentDrops.count, fallbackForError ? 2 : 0) }
    private var pausedForDrops = false

    init() {
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, self.enabled, let device = note.object as? AVCaptureDevice,
                      device.hasMediaType(.video), !device.isContinuityCamera else { return }
                if name == AVCaptureDevice.wasDisconnectedNotification, device.uniqueID == self.deviceID, self.source?.isConnected != true {
                    self.recordDrop()
                }
                self.refresh()
            })
        }
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            if let self, self.state == .denied, AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                self.refresh()
            }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        watchdog?.invalidate()
        if let stream { queue.async { stream.stop() } }
    }

    func start() {
        enabled = true
        refresh()
    }

    // Only an explicit frame-reader request retains a sample. Rendering and OCR
    // never run on the capture queue and do not require screen recording access.
    private let snapshots = DispatchQueue(label: "kvm.snapshot", qos: .userInitiated)
    func snapshot(_ completion: @escaping (CGImage?) -> Void) {
        guard state == .live, let stream, let requested else { completion(nil); return }
        let worker = snapshots
        let id = UUID()
        let deliver: (CGImage?) -> Void = { [weak self, weak stream] image in
            DispatchQueue.main.async {
                guard let self, let stream, self.stream === stream, self.requested === requested,
                      self.state == .live else { completion(nil); return }
                completion(image)
            }
        }
        queue.async {
            stream.takeFrame(id) { pixels in
                guard let pixels else { deliver(nil); return }
                worker.async {
                    let frame = CIImage(cvPixelBuffer: pixels)
                    deliver(CIContext(options: [.cacheIntermediates: false]).createCGImage(frame, from: frame.extent))
                }
            }
        }
        queue.asyncAfter(deadline: .now() + 1.5) { [weak stream] in stream?.expireFrame(id) }
    }

    /// Called on the main thread. Wake notifications can arrive before USB
    /// devices have reappeared or while a healthy stream is already running.
    func wake() {
        guard enabled, !pausedForDrops, !recovery.exhausted,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        switch state {
        case .missing, .denied:
            refresh()
        case .live, .stalled:
            checkFrames()
        default:
            break
        }
    }

    func stop() {
        enabled = false
        generation += 1
        endStream()
        transition(.idle, "预览已停止")
    }

    private func resetRecovery() {
        recovery = StreamRecovery()
        fallbackForError = false
        recentDrops.removeAll()
        pausedForDrops = false
    }

    func retry() {
        resetRecovery()
        endStream()
        start()
    }

    func selectDevice(_ id: String) {
        guard devices.contains(where: { $0.id == id }) else { return }
        desiredDevice = id
        notice = ""
        if deviceID != id {
            formatID = Format.auto.id
            formats = [.auto]
            deviceID = id
        }
        retry()
    }

    func selectFormat(_ id: String) {
        guard formats.contains(where: { $0.id == id }) else { return }
        guard state != .starting, state != .requesting else { return }
        // A saved size/rate ID does not describe the delivered pixel format.
        // Explicitly applying the same ID must also retry a fallback or a stale stream.
        formatID = id
        notice = ""
        resetRecovery()
        guard let stream, let source, source.isConnected, state == .live,
              let mode = selectedMode(), mode.nativePixels,
              requested?.mode?.nativePixels == true
        else { retry(); return }
        // Reuse the active session. A rate change must not tear down the USB input.
        let request = waitForFormat(mode)
        queue.async { stream.apply(source, request) }
    }

    func refresh() {
        guard enabled else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            guard state != .requesting else { return }
            transition(.requesting, "请允许相机访问以读取采集卡画面")
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                DispatchQueue.main.async { self?.refresh() }
            }
            return
        case .authorized:
            break
        default:
            denyAccess()
            return
        }
        generation += 1
        let token = generation
        if stream == nil { transition(.starting, "正在查找采集卡…") }
        queue.async { [weak self] in
            let sources = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.external], mediaType: .video, position: .unspecified
            ).devices.filter { $0.isConnected && !$0.isContinuityCamera }
            DispatchQueue.main.async {
                guard let self, self.enabled, self.generation == token else { return }
                guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                    self.denyAccess()
                    return
                }
                self.useDevices(sources)
            }
        }
    }

    private func denyAccess() {
        generation += 1
        endStream()
        transition(.denied, "请在“系统设置 → 隐私与安全性 → 相机”中允许访问")
    }

    private func useDevices(_ sources: [AVCaptureDevice]) {
        devices = sources.map { Device(id: $0.uniqueID, name: $0.localizedName) }
        // Never substitute a webcam if the capture card is disconnected.
        let device: AVCaptureDevice?
        if let desiredDevice {
            device = sources.first { $0.uniqueID == desiredDevice }
        } else {
            device = sources.first { $0.modelID.contains("VendorID_13407 ProductID_8497") }
                ?? sources.first { $0.localizedName == "USB3 Video" }
        }
        guard let device else {
            disconnect()
            return
        }
        if stream != nil, deviceID == device.uniqueID, source?.isConnected == true { return }
        openStream(device)
    }

    private func openStream(_ device: AVCaptureDevice, attempt: Int? = nil) {
        endStream()
        deviceID = device.uniqueID
        if preferredDevice != deviceID {
            recovery = StreamRecovery()
            preferredDevice = deviceID
            formatID = UserDefaults.standard.string(forKey: preferenceKey) ?? Format.auto.id
        }
        source = device
        modes = CaptureMode.available(on: device)
        formats = [.auto] + modes.map(\.option)
        if !formats.contains(where: { $0.id == formatID }) { formatID = Format.auto.id }
        if pausedForDrops {
            transition(.failed, "采集卡反复断开，请选择较低的帧率或直连 Mac，再点重新连接")
            return
        }
        guard !recovery.exhausted else {
            transition(.failed, Self.stallFailure)
            return
        }
        let mode = selectedMode()
        if recoveryLevel >= 2, let mode {
            formatID = Format.auto.id
            notice = "采集异常，暂用 " + mode.option.name + "，保留上次保存的格式"
        }
        let stream = VideoStream(renderer: previewLayer.sampleBufferRenderer)
        self.stream = stream
        let request = waitForFormat(mode, attempt: attempt)
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkFrames() }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        stream.onUpdate = { [weak self, weak stream] event in
            DispatchQueue.main.async {
                guard let self, let stream, self.stream === stream else { return }
                switch event {
                case .arrow(let arrow):
                    if self.state == .live { self.arrow = arrow }
                case .frame(let dimensions, let rate, let timestamp, let request, let pixels):
                    // Old callbacks cannot validate a repeat request for the same size/rate.
                    guard request === self.requested else { return }
                    let format = request.mode?.option
                    self.recovery.frame(at: timestamp)
                    if self.receivedPixels != pixels { self.receivedPixels = pixels }
                    if !self.verified, rate > 0 {
                        self.verified = true
                        if let format, abs(rate - format.rate) > max(2, format.rate * 0.15) {
                            self.notice = "实际帧率偏低，请检查采集卡带宽或选择较低的帧率"
                        } else if self.recoveryLevel < 2 {
                            UserDefaults.standard.set(self.formatID, forKey: self.preferenceKey)
                        }
                        if CommandLine.arguments.contains("--diagnostics") {
                            NSLog("UVC 实收 %.0f × %.0f @ %.1f fps %@", dimensions.width, dimensions.height, rate, pixels)
                        }
                    }
                    if self.size != dimensions { self.size = dimensions }
                    if self.fps != rate { self.fps = rate }
                    if self.state != .live { self.transition(.live, "视频已连接") }
                case .error(let reason):
                    self.handleFailure(reason)
                }
            }
        }
        let queue = queue
        queue.async { stream.run(device, request: request, on: queue) }
    }

    private func selectedMode() -> CaptureMode? {
        if recoveryLevel < 2, let choice = modes.first(where: { $0.option.id == formatID }) { return choice }
        return automaticMode()
    }

    private func automaticMode() -> CaptureMode? {
        func mode(_ width: Int, _ height: Int, _ fps: Double) -> CaptureMode? {
            modes.first { $0.width == width && $0.height == height && abs($0.rate - fps) < 0.1 }
        }
        if recoveryLevel >= 3, let low = mode(1280, 720, 30) { return low }
        if recoveryLevel < 2, source?.modelID.contains("VendorID_13407 ProductID_8497") == true,
           let full = mode(1920, 1080, 60) { return full }
        return modes.max { $0.priority < $1.priority }
    }

    private func waitForFormat(_ mode: CaptureMode?, attempt: Int? = nil) -> CaptureRequest {
        arrow = nil
        let request = CaptureRequest(mode)
        requested = request
        verified = false
        receivedPixels = ""
        fps = 0
        recovery.begin(at: ProcessInfo.processInfo.systemUptime)
        if let attempt {
            transition(.starting, "视频中断，正在第 \(attempt) 次自动重连…")
        } else {
            transition(.starting, mode.map { "正在切换到 " + $0.option.name } ?? "正在等待第一帧…")
        }
        return request
    }

    private func handleFailure(_ reason: String) {
        if CommandLine.arguments.contains("--diagnostics") { NSLog("UVC 失败 %@", reason) }
        // Fall back once. An error in automatic mode must never start a retry loop.
        let canRecover = recoveryLevel < 2 && source?.isConnected == true &&
            (formatID != Format.auto.id || (requested?.mode?.rate ?? 0) > 31)
        endStream()
        if canRecover {
            formatID = Format.auto.id
            fallbackForError = true
            refresh()
        } else {
            transition(.failed, reason)
        }
    }

    private static let stallFailure = "视频反复中断，已暂停自动重连。请检查连接或切换格式后重新连接"

    private func checkFrames() {
        guard enabled, stream != nil else { return }
        switch recovery.poll(at: ProcessInfo.processInfo.systemUptime) {
        case .none:
            break
        case .startupTimeout:
            handleFailure("未收到所选格式的视频帧，请切换格式或重新连接")
        case .stalled:
            fps = 0
            arrow = nil
            transition(.stalled, "未收到视频帧，正在等待画面恢复…")
        case .reopen(let attempt):
            // Reopen only the current input. User-initiated retry() would also
            // clear the USB drop history and any existing format downgrade.
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                denyAccess()
                return
            }
            guard let source, source.isConnected else {
                recordDrop()
                refresh()
                return
            }
            openStream(source, attempt: attempt)
        case .exhausted:
            endStream()
            transition(.failed, Self.stallFailure)
        }
    }

    private func recordDrop() {
        let now = ProcessInfo.processInfo.systemUptime
        recentDrops = recentDrops.filter { now - $0 < 45 } + [now]
        pausedForDrops = recentDrops.count >= 5
        disconnect()
    }

    private func transition(_ next: State, _ description: String) {
        status = description
        state = next
    }

    private func disconnect() {
        endStream()
        deviceID = ""
        formats = [.auto]
        transition(.missing, devices.isEmpty ? "未检测到外接采集卡" : "请连接采集卡或选择视频输入")
    }

    private func endStream() {
        watchdog?.invalidate()
        watchdog = nil
        source = nil
        modes = []
        receivedPixels = ""
        arrow = nil
        requested = nil
        if let stream {
            self.stream = nil
            queue.async { stream.stop() }
        }
        fps = 0
        size = .zero
    }
}

/// Selection identity is independent of the persisted resolution and frame-rate ID.
private final class CaptureRequest {
    let mode: CaptureMode?
    init(_ mode: CaptureMode?) { self.mode = mode }
}

private struct CaptureMode {
    let format: AVCaptureDevice.Format
    let duration: CMTime
    let option: VideoCapture.Format
    let width: Int
    let height: Int
    let rate: Double

    var nativePixels: Bool {
        switch format.formatDescription.mediaSubType.rawValue {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_32BGRA:
            return true
        default: return false
        }
    }

    // For recovery and unknown devices, prefer 1080p30.
    var priority: Double {
        let area = Double(width * height) / (1920 * 1080)
        return min(rate / 30, 1) - abs(rate - 30) / 300 + min(area, 1) - max(area - 1, 0) * 0.1
    }

    static func available(on device: AVCaptureDevice) -> [CaptureMode] {
        // For identical size/rate options, prefer AVFoundation's 420v (NV12)
        // on the 345f:2131 as well. This does not identify the USB wire format.
        let preferredPixels = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var choices: [String: CaptureMode] = [:]
        for format in device.formats where format.mediaType == .video {
            let dimensions = format.formatDescription.dimensions
            let w = Int(dimensions.width), h = Int(dimensions.height)
            guard w > 0, h > 0 else { continue }
            for range in format.videoSupportedFrameRateRanges {
                var durations = [range.minFrameDuration, range.maxFrameDuration]
                for rate: Int32 in [24, 25, 30, 50, 60] {
                    let period = CMTime(value: 1, timescale: rate)
                    if period > range.minFrameDuration && period < range.maxFrameDuration {
                        durations.append(period)
                    }
                }
                for duration in durations where duration.isNumeric && duration.seconds > 0 {
                    let rate = 1 / duration.seconds
                    guard rate >= 1 else { continue }
                    let id = "\(w)x\(h)@\(Int((rate * 1000).rounded()))"
                    if choices[id] != nil && format.formatDescription.mediaSubType.rawValue != preferredPixels { continue }
                    let option = VideoCapture.Format(id: id, width: w, height: h, rate: rate)
                    choices[id] = CaptureMode(format: format, duration: duration, option: option,
                                              width: w, height: h, rate: rate)
                }
            }
        }
        return choices.values.sorted { ($0.width, $0.height, $0.rate) > ($1.width, $1.height, $1.rate) }
    }
}

/// One session per device. Configuration and sample delivery share the same serial queue.
private final class VideoStream: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Event { case arrow(ArrowSample), frame(CGSize, Double, TimeInterval, CaptureRequest, String), error(String) }
    var onUpdate: ((Event) -> Void)?
    private let renderer: AVSampleBufferVideoRenderer
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private var errorObserver: NSObjectProtocol?
    private var previousSize: CGSize = .zero
    private var previousUpdate: TimeInterval = 0
    private var count = 0
    private var running = false
    private var target: CaptureRequest?
    private var changedAt: TimeInterval = 0
    private var inspectPointer = false
    private var lastScan: TimeInterval = 0
    private var still: (id: UUID, reply: (CVPixelBuffer?) -> Void)?

    func takeFrame(_ id: UUID, reply: @escaping (CVPixelBuffer?) -> Void) {
        guard running else { reply(nil); return }
        still?.reply(nil)
        still = (id, reply)
    }

    func expireFrame(_ id: UUID) {
        if let pending = still, pending.id == id {
            still = nil
            pending.reply(nil)
        }
    }

    init(renderer: AVSampleBufferVideoRenderer) {
        self.renderer = renderer
    }

    func run(_ device: AVCaptureDevice, request: CaptureRequest, on queue: DispatchQueue) {
        inspectPointer = device.localizedName == "USB3 Video" || device.modelID.contains("VendorID_13407 ProductID_8497")
        do {
            try configure(device, mode: request.mode)
        } catch {
            onUpdate?(.error("无法打开采集卡 · \(error.localizedDescription)"))
            return
        }
        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.onUpdate?(.error(error?.localizedDescription ?? "视频采集中断，请重新连接"))
        }
        output.setSampleBufferDelegate(self, queue: queue)
        running = true
        session.startRunning()
        guard session.isRunning else {
            onUpdate?(.error("无法启动视频采集，请检查采集卡或切换格式"))
            return
        }
        // On macOS a session preset may renegotiate the UVC format on startup.
        // Apply the requested duration only once the input is streaming.
        apply(device, request)
    }

    private func configure(_ device: AVCaptureDevice, mode: CaptureMode?) throws {
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw AVError(.deviceInUseByAnotherApplication) }
        session.addInput(input)
        output.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(output) else { throw AVError(.operationNotSupportedForAsset) }
        session.addOutput(output)
        if let mode {
            let preset: AVCaptureSession.Preset?
            switch (mode.width, mode.height) {
            case (1920, 1080): preset = .hd1920x1080
            case (1280, 720): preset = .hd1280x720
            case (3840, 2160): preset = .hd4K3840x2160
            default: preset = nil
            }
            if let preset, session.canSetSessionPreset(preset) { session.sessionPreset = preset }
        }
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        // Use AVFoundation's device format for pixel buffers. Ask for decoded
        // buffers when the format is compressed.
        output.videoSettings = mode?.nativePixels == true ? [:] : nil
    }

    func apply(_ device: AVCaptureDevice, _ request: CaptureRequest) {
        guard running else { return }
        target = request
        count = 0
        previousSize = .zero
        guard let mode = request.mode else { return }
        if let reason = KVMApplyFormat(device, mode.format, mode.duration) {
            onUpdate?(.error("无法设置采集格式 · " + reason))
            return
        }
        changedAt = ProcessInfo.processInfo.systemUptime
        if CommandLine.arguments.contains("--diagnostics") {
            let size = device.activeFormat.formatDescription.dimensions
            NSLog("UVC 请求 %@，设备 %d × %d @ %.2f fps", mode.option.name, size.width, size.height,
                  1 / device.activeVideoMinFrameDuration.seconds)
        }
    }

    func stop() {
        running = false
        if let pending = still { expireFrame(pending.id) }
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning { session.stopRunning() }
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard running, let target, sampleBuffer.isValid, sampleBuffer.numSamples > 0,
              let pixels = sampleBuffer.imageBuffer else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        let now = ProcessInfo.processInfo.systemUptime
        if let mode = target.mode, size.width != CGFloat(mode.width) || size.height != CGFloat(mode.height) {
            // The driver may finish delivering a few old buffers after reconfiguration.
            if now - changedAt > 2 {
                running = false
                onUpdate?(.error("采集卡实际输出 \(Int(size.width)) × \(Int(size.height))，与所选分辨率不符"))
            }
            return
        }
        // Enqueue for display first. Pointer detection can take several ms.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        if renderer.isReadyForMoreMediaData {
            sampleBuffer.sampleAttachments[0][.displayImmediately] = true
            renderer.enqueue(sampleBuffer)
        }
        if let pending = still {
            still = nil
            pending.reply(pixels)
        }
        if inspectPointer, now - lastScan > 0.026 {
            lastScan = now
            let arrow = KVMFindArrow(pixels)
            if arrow.x >= 0 { onUpdate?(.arrow(ArrowSample(x: arrow.x, y: arrow.y, timestamp: now))) }
        }
        let elapsed = now - previousUpdate
        count += 1
        // First frame and size changes must reach the UI immediately. Limit other updates to 1 Hz.
        if size != previousSize || elapsed >= 1 {
            let rate = size == previousSize && elapsed < 2 ? Double(count) / elapsed : 0
            let label: String
            switch CVPixelBufferGetPixelFormatType(pixels) {
            case kCVPixelFormatType_422YpCbCr8_yuvs: label = "YUY2  4:2:2"
            case kCVPixelFormatType_422YpCbCr8: label = "UYVY  4:2:2"
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: label = "NV12  4:2:0"
            case kCVPixelFormatType_32BGRA: label = "BGRA"
            default: label = ""
            }
            onUpdate?(.frame(size, rate, now, target, label))
            previousSize = size
            previousUpdate = now
            count = 0
        }
    }
}
