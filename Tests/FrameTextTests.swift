import CoreGraphics
import CoreText
import Foundation

@main
enum FrameTextTests {
    // Draw in memory, without a window, camera or pasteboard.
    static func sample(_ lines: [String]) -> CGImage {
        let context = CGContext(data: nil, width: 960, height: 300, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.setFillColor(gray: 0, alpha: 1)
        for (index, line) in lines.enumerated() {
            let face = line.utf8.allSatisfy { $0 < 128 } ? "Menlo-Regular" : "PingFangSC-Regular"
            let text = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(face as CFString, 46, nil)
            ])
            context.textPosition = CGPoint(x: 40, y: 225 - 86 * index)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        return context.makeImage()!
    }

    static func main() throws {
        let frame = CGRect(x: 30, y: 60, width: 480, height: 150)
        let size = CGSize(width: 960, height: 300)
        let a = CGPoint(x: 30, y: 60)
        let b = CGPoint(x: 510, y: 110)
        let top = FrameSelection.pixels(from: a, to: b, in: frame, image: size)!
        precondition(top == CGRect(x: 0, y: 0, width: 960, height: 100))
        precondition(FrameSelection.displayed(top, in: frame, image: size) == CGRect(x: 30, y: 60, width: 480, height: 50))
        let reversed = FrameSelection.pixels(from: CGPoint(x: 270, y: 110), to: .zero, in: frame, image: size)
        precondition(reversed == CGRect(x: 0, y: 0, width: 480, height: 100))
        precondition(FrameSelection.pixels(from: .zero, to: b, in: frame, image: size) == nil)
        precondition(FrameSelection.pixels(from: a, to: a, in: frame, image: size) == nil)
        precondition(FrameSelection.pixels(from: a, to: b, in: .zero, image: size) == nil)
        let samples = [
            ["简体中文测试", "Remote Desktop", #"C:\Users\Public\readme.txt"#],
            ["return count + 42;"],
            []
        ]
        let first = try FrameText.recognize(sample(samples[0]).cropping(to: top)!)
        precondition(first == samples[0][0], "Crop did not select the first line")
        for lines in samples {
            let text = try FrameText.recognize(sample(lines))
            guard text == lines.joined(separator: "\n") else {
                print("Unexpected OCR output \(text.debugDescription)")
                exit(1)
            }
        }
        print("Frame text tests passed")
    }
}
