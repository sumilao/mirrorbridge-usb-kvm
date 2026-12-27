import SwiftUI

private let mint = Color(red: 0.34, green: 0.89, blue: 0.78)
private let bar = Color(red: 0.105, green: 0.117, blue: 0.14)
private let dim = Color.white.opacity(0.65)
private let line = Color.white.opacity(0.1)

struct Console: View {
    @ObservedObject var video: VideoCapture
    @ObservedObject var control: Controller
    @ObservedObject var input: InputRouter
    @State private var testing = false
    @State private var settingsOpen = false
    @State private var formatsOpen = false
    @State private var reading = false

    private var live: Bool { video.state == .live }
    private var deviceName: String {
        video.devices.first { $0.id == video.deviceID }?.name ?? "视频输入"
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack {
                Preview(capture: video, input: input)
                    .accessibilityLabel("采集卡画面")
                if !live { placeholder }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if input.active {
                    GeometryReader { proxy in
                        let rect = input.protection(in: CGRect(origin: .zero, size: proxy.size)).control
                        Rectangle().strokeBorder(mint.opacity(0.85), lineWidth: 1.5)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: proxy.size.height - rect.midY)
                    }.allowsHitTesting(false)
                }
            }
            footer
        }
        .background(bar)
        .preferredColorScheme(.dark)
        .tint(mint)
        .onReceive(input.settingsRequested) { settingsOpen = true }
        .sheet(isPresented: $reading) { FrameReader(video: video) }
        .onChange(of: settingsOpen || formatsOpen || reading) { _, open in
            input.panelOpen = open
            if open { input.release() }
        }
        .onChange(of: video.deviceID) { _, _ in formatsOpen = false }
    }

    private var toolbar: some View {
        HStack(spacing: 11) {
            Menu {
                Section("视频输入") {
                    if video.devices.isEmpty { Text("未发现外接视频设备") }
                    ForEach(video.devices) { item in
                        Button {
                            input.release()
                            if item.id != video.deviceID { input.setViewOnly(true) }
                            video.selectDevice(item.id)
                        } label: {
                            if item.id == video.deviceID { Label(item.name, systemImage: "checkmark") }
                            else { Text(item.name) }
                        }
                    }
                }
                Divider()
                Button("重新连接采集卡") { input.release(); video.retry() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "video.fill").foregroundStyle(live ? mint : dim)
                    Text(deviceName).fontWeight(.medium).lineLimit(1).truncationMode(.tail).frame(maxWidth: 108, alignment: .leading)
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(dim)
                }
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            Button {
                input.release()
                formatsOpen.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.expand.vertical")
                    Text("分辨率").font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(dim)
                }.padding(.horizontal, 8).frame(height: 26)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
            .fixedSize()
            .disabled(video.formats.count < 2 || video.state == .starting)
            .help("设置采集分辨率和帧率")
            .popover(isPresented: $formatsOpen, arrowEdge: .bottom) {
                FormatPanel(video: video) { selection in
                    formatsOpen = false
                    if let selection { video.selectFormat(selection.id) }
                }
            }
            Divider().frame(height: 18)
            Button { input.release(); settingsOpen.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: "keyboard")
                    Text(control.state.name).font(.system(size: 12))
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(dim)
                }.foregroundStyle(control.state == .ready ? mint : Color.orange)
            }
            .help("串口连接与键鼠设置")
            .popover(isPresented: $settingsOpen, arrowEdge: .bottom) { connection }
            Spacer(minLength: 4)
            if input.useHelper {
                Button { input.release(); settingsOpen = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "display")
                        Text(helperLabel).monospacedDigit().lineLimit(1)
                    }
                    .foregroundStyle(input.helper.ready && input.helper.lastFailure.isEmpty ? mint : .orange)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 9).frame(height: 26)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                }
                .help("Windows 助手 · 空闲探测的指令往返，不含视频延迟。点按查看详情")
            } else {
                ViewThatFits(in: .horizontal) {
                    directions
                    Menu("副屏") {
                        ForEach(ScreenDirection.allCases, id: \.self) { side in
                            Button("移到主屏" + side.rawValue + "侧的副屏") { input.crossScreen(side) }
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                }.disabled(!live || !control.usable || input.active || !input.allowsInput)
            }
            Divider().frame(height: 18)
            Button {
                input.cancelInput()
                reading = true
            } label: {
                Image(systemName: "text.viewfinder").font(.system(size: 16)).frame(width: 22, height: 25)
            }.help("提取画面文字 · 在 Mac 上框选识别").accessibilityLabel("提取画面文字").disabled(!live)
            Button {
                input.setViewOnly(!input.viewOnly)
            } label: {
                Image(systemName: input.viewOnly ? "eye.fill" : "eye")
                    .font(.system(size: 15)).frame(width: 24, height: 25)
                    .foregroundStyle(input.viewOnly ? mint : .primary)
            }.help(input.viewOnly ? "退出仅预览，恢复键鼠功能" : "仅预览，暂停转发所有键鼠操作")
                .accessibilityLabel(input.viewOnly ? "退出仅预览" : "仅预览")
            Menu {
                Button("Esc") { input.chord(0, 0x29) }
                Button("Ctrl + Alt + Delete") { input.chord(5, 0x4c) }
                Button("Ctrl + Shift + Esc  任务管理器") { input.chord(3, 0x29) }
                Divider()
                Button("Win + D  显示桌面") { input.chord(8, 0x07) }
                Button("Win + E  文件资源管理器") { input.chord(8, 0x08) }
                Button("Win + Tab  任务视图") { input.chord(8, 0x2b) }
                Button("Win + P  投影设置") { input.chord(8, 0x13) }
                Button("Alt + Tab") { input.chord(4, 0x2b) }
                Button("Win / Command") { input.chord(8, 0) }
                Button("Print Screen") { input.chord(0, 0x46) }
                Button("Delete") { input.chord(0, 0x4c) }
                Menu("功能键") {
                    ForEach(1...12, id: \.self) { i in
                        Button("F\(i)") { input.chord(0, UInt8(0x39 + i)) }
                    }
                }
            } label: { Image(systemName: "command.square").font(.system(size: 17)) }
                .disabled(!live || !control.usable || !input.allowsInput || input.helper.testing)
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("发送特殊按键")
            Button { input.release(); input.canvas?.window?.toggleFullScreen(nil) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 14, weight: .medium))
                    .frame(width: 20, height: 25)
            }.help("切换全屏").accessibilityLabel("切换全屏")
            Button {
                if input.viewOnly { input.setViewOnly(false) }
                else if input.active { input.release() }
                else if !input.canBegin { settingsOpen = true }
                else { input.begin() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: input.viewOnly ? "eye" : input.active ? "escape" : (input.canBegin ? "cursorarrow" : "slider.horizontal.3"))
                    Text(input.viewOnly ? "允许控制" : input.active ? "释放控制" : (input.canBegin ? "开始控制" : "键鼠设置")).fixedSize()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.86))
                .padding(.horizontal, 13).frame(height: 28)
                .background(input.active ? Color.orange : mint, in: RoundedRectangle(cornerRadius: 8))
            }.disabled(!live && (control.usable || input.viewOnly)).opacity(!live && (control.usable || input.viewOnly) ? 0.5 : 1)
        }
        .buttonStyle(.plain).padding(.horizontal, 16).frame(height: 48)
        .background(bar).overlay(alignment: .bottom) { line.frame(height: 1) }
    }

    private var helperLabel: String {
        if !input.helper.ready { return "助手未就绪" }
        if !input.active && !input.helper.lastFailure.isEmpty { return "上次控制失败" }
        if input.active { return input.helper.confirmed ? "助手控制中" : "正在定位" }
        if let ms = input.helper.roundTripMS { return "助手 · \(ms) ms" }
        return "助手已连接"
    }

    private var directions: some View {
        HStack(spacing: 3) {
            Text("副屏").font(.system(size: 12)).foregroundStyle(dim).padding(.trailing, 3)
            ForEach(ScreenDirection.allCases, id: \.self) { side in
                Button { input.crossScreen(side) } label: {
                    Image(systemName: side.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(input.lastDirection == side && input.relative ? mint : Color.primary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("移到主屏" + side.rawValue + "侧的副屏")
                .help("向" + side.rawValue + "跨屏，自动切换为相对鼠标")
            }
        }
        .fixedSize()
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Circle().fill(live ? mint : dim).frame(width: 7, height: 7)
            if live {
                Button { input.release(); formatsOpen = true } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: "\(Int(video.size.width)) × \(Int(video.size.height))")
                        if video.fps > 0 {
                            Text("·")
                            Text(String(format: "%.1f fps", video.fps)).monospacedDigit()
                        }
                        Image(systemName: "chevron.down").font(.system(size: 9))
                    }
                }.buttonStyle(.plain).disabled(input.active || video.formats.count < 2)
                    .help("实收分辨率与帧率，点击更改采集格式")
                if !video.notice.isEmpty {
                    Text(video.notice).foregroundStyle(.orange).help(video.notice)
                }
            } else { Text("视频未就绪") }
            Spacer()
            if live && control.usable && !input.viewOnly {
                Button { settingsOpen = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "computermouse")
                        Text(input.useHelper ? "Windows 助手" : input.following ? "跟随 Mac 指针" : (input.relative ? String(format: "单光标 %.1f×", input.speed) : "绝对鼠标"))
                        if input.protectedEdge != .off {
                            Text("·  " + input.guardEdge.rawValue + "提前释放 " + input.marginLabel)
                        } else if input.useHelper || input.autoRelease { Text("·  移出释放") }
                        if !input.active { Image(systemName: "slider.horizontal.3") }
                    }
                }.buttonStyle(.plain).disabled(input.active)
                    .help("设置鼠标速度、接管方式和副屏边缘保护")
                Text("·")
            }
            if input.viewOnly {
                Label("仅预览  ·  已停止转发键鼠", systemImage: "eye.fill").foregroundStyle(mint)
            } else if input.active {
                Text("Esc").font(.system(size: 10, weight: .semibold)).padding(.horizontal, 4).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(dim))
                Text(input.useHelper && !input.helper.confirmed ? "正在确认采集屏" : input.finding ? "正在向右找回箭头" : "释放控制").foregroundStyle(mint)
            } else if live && control.usable {
                if input.useHelper && !input.helper.ready {
                    Text(input.helper.status).foregroundStyle(.orange)
                } else if input.useHelper && !input.helper.lastFailure.isEmpty {
                    Text(input.helper.lastFailure).foregroundStyle(.orange).help("点按上方助手查看诊断或重试定位")
                } else if input.findFailed && input.visionEnabled && input.findOnEntry {
                    Text("未见白色箭头，点副屏 → 找回").foregroundStyle(.orange)
                } else if input.waitingForExit {
                    Text("已释放，移出再移入接管")
                } else {
                    Text(input.hoverEnabled ? "移入画面接管，Esc 释放" : "点击画面接管，Esc 释放")
                }
            } else if !control.path.isEmpty {
                Text("\(control.path.replacingOccurrences(of: "/dev/cu.", with: ""))  ·  \(String(control.baud)) bps")
            } else {
                Text("仅预览")
            }
        }
        .foregroundStyle(dim).font(.system(size: 11)).lineLimit(1)
        .padding(.horizontal, 15).frame(height: 31)
        .background(bar).overlay(alignment: .top) { line.frame(height: 1) }
    }

    private var placeholder: some View {
        VStack(spacing: 13) {
            if [.starting, .requesting].contains(video.state) {
                ProgressView().controlSize(.regular).padding(6)
            } else {
                Image(systemName: video.state == .denied ? "lock.display" : "display.trianglebadge.exclamationmark")
                    .font(.system(size: 36, weight: .light)).foregroundStyle(dim)
            }
            Text(video.status).multilineTextAlignment(.center).font(.system(size: 14, weight: .medium))
                .frame(maxWidth: 440)
            if video.state == .denied {
                Button("打开相机权限设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } else if ![.starting, .requesting].contains(video.state) {
                Button("重新连接") { video.retry() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.046, green: 0.054, blue: 0.071))
    }

    private var exitHint: String {
        if input.useHelper {
            return "按画面坐标直接定位到采集屏，移出整幅画面即释放。助手未运行时关闭此开关即可使用原有硬件模式。"
        }
        if input.following {
            return "按 Mac 指针在画面中的位置移动，用白色箭头校准。离开绿框才释放。文字光标或遮挡会影响校准。"
        }
        if input.visionEnabled {
            return "白色箭头靠近左边缘时释放。文字光标可能被误判为离屏。找回期间暂停转发点击和按键，按 Esc 取消。"
        }
        if input.protectedEdge != .off {
            return "选择光标滑向主屏的那一边。Mac 指针靠近绿框时减速，越过绿框即释放。实际 Windows 光标仍可能跨屏。"
        }
        if input.autoRelease {
            if input.hoverEnabled {
                return "窗口在前台时移入画面即可接管。按 Esc 后，移出再移入才会重新接管。"
            }
            return input.relative
                ? "仅显示 Windows 光标。隐藏的 Mac 指针移出绿色边框时也会释放，边界可能与远端不同。"
                : "光标移出绿色边框时释放键鼠。拖动时移出也会松开鼠标按键。"
        }
        return input.relative
            ? "扩展副屏推荐。接管时只显示 Windows 光标，按 Esc 回到 Mac。"
            : "光标移出后仍可向目标电脑发送按键。按 Esc 释放。"
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("键鼠设置", systemImage: "keyboard").font(.headline)
                Spacer()
                Button("完成") { settingsOpen = false }
            }
            Picker("控制端口", selection: Binding(get: { control.path }, set: { control.select($0) })) {
                Text("未选择").tag("")
                ForEach(control.ports) { item in
                    Text((item.wch ? "WCH · " : "") + item.name).tag(item.id)
                }
            }
            HStack {
                Picker("波特率", selection: Binding(get: { control.baud }, set: { control.speed($0) })) {
                    ForEach(Controller.speeds, id: \.self) { speed in Text(String(speed)).tag(speed) }
                }
                Button("重新检测") { control.scan(force: true) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label(control.state.name, systemImage: control.state == .ready ? "checkmark.circle" : "info.circle")
                    .foregroundStyle(control.state == .ready ? mint : .orange)
                Text(control.state.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !control.lastStatus.isEmpty { Text(control.lastStatus).font(.caption) }
                if control.acknowledgements > 0 { Text("已收到键鼠指令回执").foregroundStyle(mint).font(.caption) }
            }
            .font(.system(size: 12)).lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
            if input.viewOnly {
                Label("仅预览已开启，键鼠与移动测试均已暂停", systemImage: "eye").font(.caption).foregroundStyle(mint)
            }
            Toggle("使用 Windows 助手", isOn: $input.useHelper)
                .toggleStyle(.switch).controlSize(.small)
            if input.useHelper {
                HStack {
                    Image(systemName: "display")
                    Text(input.helper.status).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button("重查助手") { input.helper.refresh() }
                        .disabled(control.state != .ready || input.helper.running)
                }.foregroundStyle(input.helper.ready ? mint : Color.orange)
                if let ms = input.helper.roundTripMS {
                    Text("最近一次空闲探测往返  \(ms) ms  ·  不含视频延迟")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                HStack {
                    Button("测试采集屏定位") { input.helper.test() }
                        .disabled(!input.allowsInput || !input.helper.ready || !live || input.helper.testing)
                        .help("经助手确认五次定位，只移动鼠标")
                    Text(input.helper.testResult.isEmpty || !input.helper.lastFailure.isEmpty ? "仅移动，不点击" : input.helper.testResult)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !input.helper.lastFailure.isEmpty {
                    Text("上次控制失败 · " + input.helper.lastFailure)
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            } else if control.canTest && input.allowsInput {
                HStack {
                    Button(testing ? "正在移动…" : "测试鼠标") {
                        testing = true
                        control.testPointer()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { testing = false }
                    }.disabled(testing || input.testingSeam)
                    if input.visionEnabled {
                        Button(input.following ? "测试跟随" : "测试左边缘") {
                            if input.following { input.testFollow() } else { input.testLeftSeam() }
                        }.disabled(input.testingSeam || testing)
                            .help(input.following ? "按五个预览位置移动箭头，包含左边缘，不点击" : "仅向左移动，检查是否能在副屏边缘停止，不点击")
                        Text(input.probeResult.isEmpty ? "仅移动，不点击" : input.probeResult)
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("光标向右再向左移动，不点击").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if control.state == .silent {
                Toggle("无应答时仍允许尝试控制", isOn: $control.allowUnverified)
            }
            Divider()
            if !input.useHelper {
                hardwareOptions
            } else {
                Toggle("移入画面自动接管", isOn: $input.autoEnter)
                    .toggleStyle(.switch).controlSize(.small)
            }
            Text(exitHint)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("互换 Command 和 Control", isOn: $input.swap)
        }
        .padding(18).frame(width: 390).buttonStyle(.automatic).preferredColorScheme(.dark)
    }

    private var hardwareOptions: some View {
        Group {
            Picker("鼠标", selection: $input.relative) {
                Text("主屏 · 绝对定位").tag(false)
                Text("副屏 · 单光标").tag(true)
            }.pickerStyle(.segmented)
            if input.visionEnabled {
                Toggle("跟随 Mac 指针位置", isOn: $input.followPointer)
                    .toggleStyle(.switch).controlSize(.small)
            }
            if input.relative && !input.following {
                HStack {
                    Text("移动速度")
                    Slider(value: $input.speed, in: InputRouter.speedRange, step: 0.1)
                        .accessibilityLabel("鼠标移动速度")
                    Text(String(format: "%.1f×", input.speed)).monospacedDigit().frame(width: 42)
                    Button { input.speed = InputRouter.defaultSpeed } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }.buttonStyle(.plain).help("恢复到 1.6×").accessibilityLabel("恢复默认速度")
                }
            } else if !input.relative {
                Picker("桌面比例", selection: $input.aspect) {
                    ForEach(DesktopAspect.allCases, id: \.self) { ratio in Text(ratio.rawValue).tag(ratio) }
                }
            }
            Toggle("移出画面自动释放键鼠", isOn: $input.autoRelease)
                .toggleStyle(.switch).controlSize(.small)
            if input.autoRelease {
                Toggle("移入画面自动接管", isOn: $input.autoEnter)
                    .toggleStyle(.switch).controlSize(.small)
                if input.relative {
                    Picker("边缘保护", selection: $input.guardEdge) {
                        ForEach(GuardEdge.allCases, id: \.self) { edge in Text(edge.rawValue).tag(edge) }
                    }.pickerStyle(.segmented)
                    if input.guardEdge != .off {
                        HStack {
                            Text("提前释放")
                            Slider(value: $input.margin, in: 0.1...20, step: 0.1)
                                .accessibilityLabel("提前释放距离百分比")
                            Text(input.marginLabel).monospacedDigit().frame(width: 46)
                        }
                    }
                }
            }
            if input.visionEnabled && input.hoverEnabled {
                Toggle("移入时找不到白色箭头，尝试向右找回", isOn: $input.findOnEntry)
                    .toggleStyle(.switch).controlSize(.small)
            }
        }
    }
}

/// The draft stays local while the live FPS counter updates. Only Apply touches AVFoundation.
private struct FormatPanel: View {
    typealias Format = VideoCapture.Format
    @ObservedObject var video: VideoCapture
    @State private var draft: Format
    let close: (Format?) -> Void

    init(video: VideoCapture, close: @escaping (Format?) -> Void) {
        self.video = video
        _draft = State(initialValue: video.formats.first { $0.id == video.formatID } ?? .auto)
        self.close = close
    }

    private var resolutions: [String] {
        video.formats.reduce(into: [String]()) { list, format in
            if !list.contains(format.resolution) { list.append(format.resolution) }
        }
    }
    private var actual: String { "\(Int(video.size.width)) × \(Int(video.size.height))" }
    private var rates: [Format] {
        video.formats.filter { $0 != .auto && $0.resolution == (draft == .auto ? actual : draft.resolution) }
    }

    private func choose(_ resolution: String) {
        let target = draft == .auto ? (video.fps > 0 ? video.fps : 30) : draft.rate
        draft = video.formats.filter { $0.resolution == resolution }
            .min { abs($0.rate - target) < abs($1.rate - target) } ?? .auto
    }

    private func option(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 12, weight: .medium)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 29)
                .foregroundStyle(selected ? Color.black.opacity(0.88) : Color.primary)
                .background(selected ? mint : Color.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("采集格式").font(.headline)
                Spacer()
                if video.state == .live {
                    Text("实收  " + actual + String(format: "  ·  %.1f fps", video.fps))
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("分辨率").fontWeight(.medium)
                Spacer()
                if video.state == .live, !video.receivedPixels.isEmpty {
                    Text(video.receivedPixels).font(.caption).foregroundStyle(mint)
                }
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 3), spacing: 7) {
                    ForEach(resolutions, id: \.self) { resolution in
                        option(resolution, selected: resolution == draft.resolution) { choose(resolution) }
                    }
                }
            }.frame(height: min(210, CGFloat((resolutions.count + 2) / 3) * 36 - 6))
            if !rates.isEmpty {
                Text("帧率  ·  fps").fontWeight(.medium)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 5), spacing: 7) {
                    ForEach(rates) { mode in
                        option(mode.fpsLabel, selected: mode == draft) { draft = mode }
                    }
                }
            }
            Text("这里列出 macOS 可用的采集格式。HDMI 信号分辨率需在 Windows 显示设置中调整。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !video.notice.isEmpty {
                Text(video.notice).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Text(draft == .auto ? "自动 · " + video.automaticName : draft.name)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { close(nil) }.keyboardShortcut(.cancelAction)
                Button("应用") { close(draft) }.keyboardShortcut(.defaultAction)
                    .disabled(!video.formats.contains(draft) || video.state == .starting)
            }.buttonStyle(.automatic)
        }
        .padding(18).frame(width: 394).preferredColorScheme(.dark).tint(mint)
    }
}
