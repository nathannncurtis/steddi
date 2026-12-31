import AppKit

// carplay-tap <across 0-1> <down 0-1>: clicks a spot in the simulator's car window.
let args = CommandLine.arguments
let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
var car: CGRect?
for window in all where window[kCGWindowOwnerName as String] as? String == "Simulator" {
    guard let dict = window[kCGWindowBounds as String] as? NSDictionary,
          let frame = CGRect(dictionaryRepresentation: dict) else { continue }
    print("window", window[kCGWindowName as String] ?? "", frame)
    if frame.width > frame.height, frame.height > 150 { car = car ?? frame }
}
guard let car else { print("no car window"); exit(3) }
let title: CGFloat = 28
let point = CGPoint(x: car.minX + car.width * Double(args[1])!, y: car.minY + title + (car.height - title) * Double(args[2])!)
print("tap", point)
for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(120_000)
}
