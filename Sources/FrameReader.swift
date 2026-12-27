import SwiftUI

// The sheet owns its still and review text. No clipboard read or automatic copy.
struct FrameReader: View {
    let video: VideoCapture
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var selection: CGRect?
    @State private var review: String?
    @State private var progress = ""
    @State private var message = ""
    @State private var token = UUID()
    private static let worker = DispatchQueue(label: "kvm.vision", qos: .userInitiated)
    private var busy: Bool { !progress.isEmpty }

    private func capture() {
        let request = UUID()
        token = request
        selection = nil
        review = nil
        image = nil
        message = ""
        progress = "正在取帧…"
        video.snapshot { frame in
            guard token == request else { return }
            progress = ""
            image = frame
            if frame == nil { message = "没有收到新画面。请检查视频连接后重新取帧。" }
        }
    }

    private func recognize(whole: Bool) {
        guard let image, !busy else { return }
        let crop: CGImage
        if whole {
            crop = image
            selection = nil
        } else {
            guard let selection, let part = image.cropping(to: selection) else { return }
            crop = part
        }
        let request = UUID()
        token = request
        progress = "正在本机识别…"
        message = ""
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if token == request && busy { progress = "首次加载识别模型可能需要几十秒…" }
        }
        Self.worker.async {
            let result = try? FrameText.recognize(crop)
            DispatchQueue.main.async {
                guard token == request else { return }
                progress = ""
                guard let result else { message = "识别失败，请缩小选区后重试。"; return }
                if result.isEmpty { message = "没有识别到文字，请重新框选。" }
                else { review = result }
            }
        }
    }

    private func preview(_ image: CGImage) -> some View {
        GeometryReader { proxy in
            let size = CGSize(width: image.width, height: image.height)
            let frame = Pixel.region(inside: CGRect(origin: .zero, size: proxy.size), video: size)
            ZStack(alignment: .topLeading) {
                Color.black
                Image(decorative: image, scale: 1).resizable()
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                if let selection {
                    let area = FrameSelection.displayed(selection, in: frame, image: size)
                    Path { path in
                        path.addRect(frame)
                        path.addRect(area)
                    }.fill(Color.black.opacity(0.48), style: FillStyle(eoFill: true))
                    Rectangle().strokeBorder(Color.mint, lineWidth: 2)
                        .frame(width: area.width, height: area.height)
                        .offset(x: area.minX, y: area.minY)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                guard !busy else { return }
                message = ""
                selection = FrameSelection.pixels(from: drag.startLocation, to: drag.location,
                                                   in: frame, image: size)
            })
        }
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 800)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("提取画面文字", systemImage: "text.viewfinder").font(.headline)
                Spacer()
                Text(review == nil ? "静帧  ·  拖动框选文字，或识别整幅画面" : "请核对识别结果，尤其是路径和数字")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ZStack {
                if review != nil {
                    TextEditor(text: Binding(get: { review ?? "" }, set: { review = $0 }))
                        .font(.system(.body, design: .monospaced)).padding(8)
                        .scrollContentBackground(.hidden).background(.black.opacity(0.3))
                } else if let image {
                    preview(image)
                } else {
                    Color.black.opacity(0.3)
                    if busy { ProgressView() } else { Image(systemName: "video.slash").font(.largeTitle) }
                }
            }
            .frame(height: min(510, screen.height * 0.58)).clipShape(RoundedRectangle(cornerRadius: 7))
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(progress)
                } else if !message.isEmpty { Text(message).foregroundStyle(.orange) }
                else { Text("本机识别中英文，不保存画面").foregroundStyle(.secondary) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if let review {
                    Button("重新框选") { self.review = nil; message = "" }
                    Button("复制到 Mac") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        if board.setString(review, forType: .string) { dismiss() }
                        else { message = "未能写入剪贴板" }
                    }.keyboardShortcut(.defaultAction).disabled(review.isEmpty)
                } else {
                    Button("重新取帧") { capture() }.disabled(busy)
                    Button("识别全图") { recognize(whole: true) }.disabled(busy || image == nil)
                    Button("识别选区") { recognize(whole: false) }.keyboardShortcut(.defaultAction)
                        .disabled(busy || selection == nil)
                }
            }.buttonStyle(.automatic)
        }
        .padding(18).frame(width: min(940, screen.width * 0.88))
        .preferredColorScheme(.dark).tint(.mint)
        .onAppear { capture() }
        .onDisappear { token = UUID(); image = nil; review = nil }
    }
}
