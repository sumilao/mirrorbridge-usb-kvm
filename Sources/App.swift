import AppKit
import SwiftUI
import Combine

@main
final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let video = VideoCapture()
    private let control = Controller()
    private lazy var input = InputRouter(video: video, control: control)
    private var window: NSWindow!
    private var observers = Set<AnyCancellable>()
    private var asleep = false
    private var inactiveSession = false
    private var resumeTask: DispatchWorkItem?

    static func main() {
        let app = NSApplication.shared
        let delegate = Application()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ note: Notification) {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于镜桥 KVM", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏镜桥 KVM", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出镜桥 KVM", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let menu = NSMenu(title: "窗口")
        menu.addItem(withTitle: "最小化", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        menu.addItem(withTitle: "切换全屏", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.control, .command]
        menu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = menu
        NSApp.mainMenu = main
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let width = min(1280, screen.width * 0.88, (screen.height - 155) * 16 / 9).rounded(.down)
        let size = NSSize(width: width, height: (width * 9 / 16).rounded() + 79)
        let content = NSHostingView(rootView: Console(video: video, control: control, input: input))
        content.sizingOptions = []
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "镜桥 KVM"
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(srgbRed: 0.105, green: 0.117, blue: 0.14, alpha: 1)
        window.contentMinSize = NSSize(width: 780, height: 430)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        window.contentView = content
        window.center()
        window.setFrameAutosaveName("MirrorKVMConsole")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if CommandLine.arguments.contains("--diagnostics") {
            // Only capture stream metadata. Never print input events or video data.
            video.$status.sink { NSLog("UVC %@", $0) }.store(in: &observers)
            // Sample each new stream or format, then log a minute apart.
            var samples = 0
            video.$fps.sink { [weak self] rate in
                guard rate > 0 else { samples = 0; return }
                samples += 1
                guard samples <= 60 || samples.isMultiple(of: 60) else { return }
                let size = self?.video.size ?? .zero
                NSLog("UVC %.0f x %.0f, %.1f fps %@", size.width, size.height, rate, self?.video.receivedPixels ?? "")
            }.store(in: &observers)
            control.$state.sink { NSLog("USB %@", $0.name) }.store(in: &observers)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.publisher(for: name).sink { [weak self] note in
                self?.workspaceChanged(note.name)
            }.store(in: &observers)
        }
        control.start()
        video.start()
    }

    private func workspaceChanged(_ name: Notification.Name) {
        switch name {
        case NSWorkspace.willSleepNotification: asleep = true
        case NSWorkspace.didWakeNotification:
            guard asleep else { video.wake(); return }
            asleep = false
        case NSWorkspace.sessionDidResignActiveNotification: inactiveSession = true
        case NSWorkspace.sessionDidBecomeActiveNotification:
            guard inactiveSession else { return }
            inactiveSession = false
        default: return
        }
        resumeTask?.cancel()
        if asleep || inactiveSession {
            input.suspend()
            control.suspend()
            return
        }
        // Give the USB hub time to enumerate. Never start a control session on wake.
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.asleep, !self.inactiveSession else { return }
            self.video.wake()
            self.control.start()
            self.input.resume()
        }
        resumeTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: task)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        resumeTask?.cancel()
        input.cancelInput()
        control.stop()
        video.stop()
    }
}
