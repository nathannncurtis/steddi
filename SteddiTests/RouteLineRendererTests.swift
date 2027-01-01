import Testing
import MapKit
import UIKit
@testable import Steddi

@Suite("Route line renderers")
struct RouteLineRendererTests {

    private struct Pixel {
        let red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8
    }

    private static let side = 64

    private static func line() -> MKPolyline {
        let coords = [TestGrid.at(-1000, 0), TestGrid.at(1000, 0)]
        return MKPolyline(coordinates: coords, count: 2)
    }

    /// Draws the tile around the middle of the line, one pixel per map point.
    private static func draw(_ renderer: MKPolylineRenderer, tileZoom: CGFloat = 1) -> [Pixel] {
        let middle = MKMapPoint(TestGrid.at(0, 0))
        let half = Double(side) / 2
        let rect = MKMapRect(x: middle.x - half, y: middle.y - half, width: Double(side), height: Double(side))
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            let origin = renderer.point(for: rect.origin)
            context.translateBy(x: -origin.x, y: -origin.y)
            renderer.draw(rect, zoomScale: pointScale(renderer, in: context) * tileZoom, in: context)
        }
        return (0..<side * side).map {
            Pixel(red: bytes[$0 * 4], green: bytes[$0 * 4 + 1], blue: bytes[$0 * 4 + 2], alpha: bytes[$0 * 4 + 3])
        }
    }

    /// MapKit widens lines by the screen scale. This zoom cancels it, so one point of width is one pixel.
    private static func pointScale(_ renderer: MKPolylineRenderer, in context: CGContext) -> MKZoomScale {
        context.saveGState()
        defer { context.restoreGState() }
        renderer.applyStrokeProperties(to: context, atZoomScale: 1)
        context.setLineCap(.butt)
        context.beginPath()
        context.move(to: .zero)
        context.addLine(to: CGPoint(x: 100, y: 0))
        context.replacePathWithStrokedPath()
        let height = context.boundingBoxOfPath.height
        context.beginPath()
        return height > 0 ? height / renderer.lineWidth : 1
    }

    /// `offset` counts whole pixels above the center of the line.
    private static func pixel(_ pixels: [Pixel], x: Int, offset: Int) -> Pixel {
        pixels[(side - 1 - (side / 2 + offset)) * side + x]
    }

    private static func style(_ renderer: RouteLineRenderer) {
        renderer.strokeColor = UIColor.red.withAlphaComponent(RouteLook.alpha)
        renderer.lineWidth = 8
    }

    @Test("Drawing on many threads never changes the line's color or width")
    func concurrentDrawing() {
        let renderer = RouteLineRenderer(polyline: Self.line())
        Self.style(renderer)
        renderer.strokeColor = .red
        let lock = NSLock()
        var wrong = 0
        DispatchQueue.concurrentPerform(iterations: 500) { _ in
            let pixels = Self.draw(renderer)
            let bad = (0..<Self.side).filter {
                let center = Self.pixel(pixels, x: $0, offset: 0)
                return center.red < 240 || center.blue > 20
            }.count
            lock.lock()
            wrong += bad
            lock.unlock()
        }
        #expect(wrong == 0)
        #expect(renderer.strokeColor == UIColor.red)
        #expect(renderer.lineWidth == 8)
    }

    @Test("No edge: the line stops where its width ends")
    func noEdge() {
        let renderer = RouteLineRenderer(polyline: Self.line())
        Self.style(renderer)
        let pixels = Self.draw(renderer)
        #expect(Self.pixel(pixels, x: 32, offset: 2).alpha > 170)
        #expect(Self.pixel(pixels, x: 32, offset: 5).alpha == 0)
        #expect(Self.pixel(pixels, x: 32, offset: -6).alpha == 0)
    }

    @Test("A warning is never in the driver's own color, and neither is the speed on a past drive")
    @MainActor
    func meaningBeforeAccent() {
        for accent in SteddiTheme.AccentOption.allCases {
            for kind in CameraReportKind.allCases { #expect(kind.kindRGB != accent.rgb) }
            #expect(SpeedColoredRouteMap.movingColor != accent.rgb)
        }
        let moving = SpeedColoredRouteMap.movingColor
        #expect(ContrastRatio.ratio(moving, RGBColor(1, 1, 1)) >= 3)
        #expect(ContrastRatio.ratio(moving, ThemePalette.dark.surfacePrimary) >= 3)
    }

    @Test("The line is as strong while it draws itself as when it is done")
    func noJump() {
        let renderer = NavRouteRenderer(polyline: Self.line())
        Self.style(renderer)
        let done = Self.pixel(Self.draw(renderer), x: 8, offset: 0).alpha
        renderer.animationProgress = 0.9
        #expect(Self.pixel(Self.draw(renderer), x: 8, offset: 0).alpha == done)
    }

    @Test("Every color stands out from a light map's white roads", arguments: SteddiTheme.AccentOption.allCases)
    func standsOutByDay(accent: SteddiTheme.AccentOption) {
        let white = RGBColor(1, 1, 1)
        let line = RouteLook.color(accent.rgb, onDarkMap: false)
        #expect(ContrastRatio.ratio(.lerp(white, line, RouteLook.alpha), white) >= 3)
        #expect(line.r > accent.rgb.r * 0.5, "Still the driver's color, not near black")
        #expect(RouteLook.color(accent.rgb, onDarkMap: true) == accent.rgb)
    }

    @Test("Road ahead is one even highlight; the arrow has eaten the road behind")
    func activeRoute() {
        let renderer = NavRouteRenderer(polyline: Self.line())
        Self.style(renderer)
        renderer.traveledDistance = 1000
        let pixels = Self.draw(renderer)

        let center = Self.pixel(pixels, x: 56, offset: 0)
        #expect(center.alpha > 170 && center.alpha < 210)
        #expect(Self.pixel(pixels, x: 56, offset: 2).alpha == center.alpha)
        for offset in [0, 2, 4] { #expect(Self.pixel(pixels, x: 8, offset: offset).alpha == 0) }
    }

    @Test("A width taken from the camera is the same on every tile level", arguments: [CGFloat(0.5), 1, 2])
    func steadyWidth(tileZoom: CGFloat) {
        let renderer = NavRouteRenderer(polyline: Self.line())
        Self.style(renderer)
        renderer.groundWidth = 16
        let pixels = Self.draw(renderer, tileZoom: tileZoom)
        #expect(Self.pixel(pixels, x: 32, offset: 6).red > 170)
        #expect(Self.pixel(pixels, x: 32, offset: 9).alpha == 0)
    }

    @Test("The line is redrawn for a real change of scale, not for a small one")
    @MainActor
    func lineScale() {
        #expect(NavMapFollower.lineScale(shown: nil, measured: 0.5) == 0.5)
        #expect(NavMapFollower.lineScale(shown: 0.5, measured: 0.52) == nil)
        #expect(NavMapFollower.lineScale(shown: 0.5, measured: 0.6) == 0.6)
        #expect(NavMapFollower.lineScale(shown: 0.5, measured: 0) == nil)
        #expect(NavMapFollower.lineScale(shown: 0.5, measured: .nan) == nil)
    }

    @Test("The bright part starts at the car, with no road left behind it")
    func splitMovesWithCar() {
        let renderer = NavRouteRenderer(polyline: Self.line())
        Self.style(renderer)
        #expect(Self.pixel(Self.draw(renderer), x: 8, offset: 2).alpha > 170)
        renderer.traveledDistance = 1500
        #expect(Self.pixel(Self.draw(renderer), x: 56, offset: 2).alpha == 0)
    }

    @Test("The arrow points where the road goes on screen")
    @MainActor
    func arrowAngle() throws {
        let start = CGPoint(x: 100, y: 100)
        #expect(NavMapFollower.screenAngle(from: start, to: CGPoint(x: 100, y: 60)) == 0)
        let right = try #require(NavMapFollower.screenAngle(from: start, to: CGPoint(x: 140, y: 60)))
        #expect(abs(right - .pi / 4) < 0.001)
        #expect(NavMapFollower.screenAngle(from: start, to: CGPoint(x: 101, y: 100)) == nil)
        #expect(NavMapFollower.screenAngle(from: start, to: CGPoint(x: CGFloat.nan, y: 100)) == nil)
    }
}
