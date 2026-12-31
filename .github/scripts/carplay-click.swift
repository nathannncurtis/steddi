import AppKit
import Vision

// carplay-click <screenshot.png> <word>: finds the word on screen and clicks just above it, where the icon is.
let args = CommandLine.arguments
guard let image = NSImage(contentsOfFile: args[1])?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("no screenshot"); exit(2)
}
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
try VNImageRequestHandler(cgImage: image).perform([request])
let found = (request.results ?? []).compactMap { r in r.topCandidates(1).first.map { ($0.string, r.boundingBox) } }
for (text, box) in found { print("seen:", text, box) }
guard let screen = NSScreen.main?.frame.size,
      let hit = found.last(where: { $0.0.localizedCaseInsensitiveContains(args[2]) }) else { print("not found"); exit(3) }
let lift = args.count > 3 ? Double(args[3])! : 30
let point = CGPoint(x: hit.1.midX * screen.width, y: (1 - hit.1.midY) * screen.height - lift)
print("click", point)
for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(120_000)
}
