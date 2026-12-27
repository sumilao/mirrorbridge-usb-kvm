import CoreGraphics
import Vision

enum FrameText {
    /// Recognize the supplied upright crop locally. The caller chooses the worker queue.
    static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])

        // Vision's origin is bottom-left. Group fragments by line before ordering
        // them horizontally, so a small baseline offset cannot reorder a command.
        let observations = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        var lines: [String] = []
        var row: [(box: CGRect, text: String)] = []
        func finishLine() {
            guard !row.isEmpty else { return }
            lines.append(row.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " "))
            row.removeAll(keepingCapacity: true)
        }
        for observation in observations {
            guard let text = observation.topCandidates(1).first?.string,
                  text.contains(where: { !$0.isWhitespace }) else { continue }
            let box = observation.boundingBox
            if let first = row.first?.box, first.midY - box.midY > min(first.height, box.height) * 0.5 {
                finishLine()
            }
            row.append((box, text))
        }
        finishLine()
        return lines.joined(separator: "\n")
    }
}

/// Both SwiftUI drag locations and CGImage crops use the upper-left origin.
/// Keep selection in source pixels so resizing a sheet never moves the crop.
enum FrameSelection {
    static func pixels(from start: CGPoint, to end: CGPoint, in frame: CGRect, image: CGSize) -> CGRect? {
        guard frame.width > 0, frame.height > 0, image.width > 0, image.height > 0,
              frame.contains(start), end.x.isFinite, end.y.isFinite else { return nil }
        let selection = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                               width: abs(start.x - end.x), height: abs(start.y - end.y)).intersection(frame)
        guard selection.width >= 4, selection.height >= 4 else { return nil }
        let sx = image.width / frame.width, sy = image.height / frame.height
        return CGRect(x: (selection.minX - frame.minX) * sx, y: (selection.minY - frame.minY) * sy,
                      width: selection.width * sx, height: selection.height * sy)
            .integral.intersection(CGRect(origin: .zero, size: image))
    }

    static func displayed(_ rect: CGRect, in frame: CGRect, image: CGSize) -> CGRect {
        let sx = frame.width / image.width, sy = frame.height / image.height
        return CGRect(x: frame.minX + rect.minX * sx, y: frame.minY + rect.minY * sy,
                      width: rect.width * sx, height: rect.height * sy)
    }
}
