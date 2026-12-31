import MapKit
import UIKit

/// Contrasting outline under a route line, so any accent stays legible on any tile.
enum RouteCasing {
    /// Extra width of the casing over the line, in points, split across both sides.
    static let extraWidth: CGFloat = 3

    static func color(for style: UIUserInterfaceStyle) -> UIColor {
        style == .dark
            ? UIColor(white: 0.0, alpha: 0.55)
            : UIColor(white: 1.0, alpha: 0.9)
    }

    static var current: UIColor {
        color(for: SteddiTheme.currentThemeMode.mapInterfaceStyle)
    }
}

/// Shared drawing for route lines. MapKit calls `draw` on several queues at once, so nothing
/// here writes to the renderer while drawing.
class RouteLineRenderer: MKPolylineRenderer {
    var casingColor: UIColor = RouteCasing.current

    /// Line width in map points. MapKit's own width doubles between tile levels, so a line that
    /// follows a moving camera is sized from the camera instead.
    var groundWidth: CGFloat? {
        didSet { if oldValue != groundWidth { setNeedsDisplay() } }
    }

    fileprivate private(set) var coords: [CLLocationCoordinate2D] = []
    fileprivate private(set) var cumulative: [Double] = []
    private var mapPoints: [MKMapPoint] = []

    override init(polyline: MKPolyline) {
        super.init(polyline: polyline)
        load(polyline)
    }

    override init(overlay: MKOverlay) {
        super.init(overlay: overlay)
        if let polyline = overlay as? MKPolyline { load(polyline) }
    }

    private func load(_ polyline: MKPolyline) {
        let count = polyline.pointCount
        var loaded = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: count)
        polyline.getCoordinates(&loaded, range: NSRange(location: 0, length: count))
        coords = loaded
        cumulative = RouteGeometry.cumulativeDistances(loaded)
        mapPoints = loaded.map { MKMapPoint($0) }
        lineWidth = 6
        lineCap = .round
        lineJoin = .round
    }

    fileprivate var lineColor: UIColor { strokeColor ?? SteddiTheme.accentUIColor }

    /// `groundWidth`, or the width MapKit itself would use here, in the context's units.
    fileprivate func strokeWidth(in context: CGContext, zoomScale: MKZoomScale) -> CGFloat {
        if let groundWidth { return groundWidth }
        context.saveGState()
        defer { context.restoreGState() }
        applyStrokeProperties(to: context, atZoomScale: zoomScale)
        context.beginPath()
        context.move(to: .zero)
        context.addLine(to: CGPoint(x: 100 / zoomScale, y: 0))
        context.replacePathWithStrokedPath()
        let width = context.boundingBoxOfPath.height
        context.beginPath()
        return width > 0 ? width : lineWidth / zoomScale
    }

    /// Vertex position (index plus fraction) at a distance in meters along the line.
    fileprivate func position(atDistance distance: Double) -> Double {
        guard let total = cumulative.last, total > 0, distance > 0 else { return 0 }
        guard distance < total else { return Double(cumulative.count - 1) }
        var low = 0
        var high = cumulative.count - 1
        while low + 1 < high {
            let middle = (low + high) / 2
            if cumulative[middle] <= distance { low = middle } else { high = middle }
        }
        let length = cumulative[low + 1] - cumulative[low]
        return Double(low) + (length > 0 ? (distance - cumulative[low]) / length : 0)
    }

    /// The part of the line between two vertex positions that can touch `mapRect`.
    fileprivate func visiblePath(
        from start: Double,
        to end: Double,
        in mapRect: MKMapRect,
        margin: CGFloat,
        zoomScale: MKZoomScale
    ) -> CGPath? {
        guard mapPoints.count >= 2, end > start else { return nil }
        let clip = mapRect.insetBy(dx: -Double(margin), dy: -Double(margin))
        let minimumStep = 0.5 / Double(zoomScale)
        let path = CGMutablePath()
        var previous = mapPoint(at: start)
        var penDown = false
        var index = Int(start) + 1
        while true {
            let isLast = Double(index) >= end
            let next = isLast ? mapPoint(at: end) : mapPoints[index]
            index += 1
            if !isLast, abs(next.x - previous.x) < minimumStep, abs(next.y - previous.y) < minimumStep { continue }

            let touches = max(previous.x, next.x) >= clip.minX && min(previous.x, next.x) <= clip.maxX
                && max(previous.y, next.y) >= clip.minY && min(previous.y, next.y) <= clip.maxY
            if touches {
                if !penDown { path.move(to: point(for: previous)) }
                path.addLine(to: point(for: next))
            }
            penDown = touches
            previous = next
            if isLast { break }
        }
        return path.isEmpty ? nil : path
    }

    private func mapPoint(at position: Double) -> MKMapPoint {
        let index = min(max(0, Int(position)), mapPoints.count - 1)
        let fraction = position - Double(index)
        guard fraction > 0, index + 1 < mapPoints.count else { return mapPoints[index] }
        let from = mapPoints[index]
        let to = mapPoints[index + 1]
        return MKMapPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)
    }

    fileprivate func stroke(_ path: CGPath, color: UIColor, width: CGFloat, in context: CGContext) {
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.strokePath()
    }

    fileprivate func casingWidth(for width: CGFloat) -> CGFloat {
        width * (lineWidth + RouteCasing.extraWidth) / max(lineWidth, 0.1)
    }

    fileprivate func drawWholeLine(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let width = strokeWidth(in: context, zoomScale: zoomScale)
        let casing = casingWidth(for: width)
        guard let path = visiblePath(
            from: 0, to: Double(coords.count - 1), in: mapRect, margin: casing, zoomScale: zoomScale
        ) else { return }
        stroke(path, color: casingColor, width: casing, in: context)
        stroke(path, color: lineColor, width: width, in: context)
    }
}

/// A route line with a casing, for previews and alternates.
final class CasedPolylineRenderer: RouteLineRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        drawWholeLine(mapRect, zoomScale: zoomScale, in: context)
    }
}

/// Path math for the route draw-on, free of any map context.
enum RouteDrawGeometry {

    /// The visible prefix of `coords` at `progress`, ending at an interpolated
    /// point partway along the boundary segment.
    ///
    /// - `progress <= 0` → empty (nothing drawn yet).
    /// - `progress >= 1` → the whole polyline.
    /// - otherwise → vertices up to the boundary plus the interpolated tip.
    ///
    /// `cumulative` must be the running arc length per vertex (same count as
    /// `coords`); pass `RouteGeometry.cumulativeDistances(coords)`.
    static func partialPath(
        coords: [CLLocationCoordinate2D],
        cumulative: [Double],
        progress: Double
    ) -> [CLLocationCoordinate2D] {
        guard coords.count >= 2, cumulative.count == coords.count,
              let total = cumulative.last, total > 0 else {
            return coords
        }
        if progress <= 0 { return [] }
        if progress >= 1 { return coords }

        let target = total * progress

        var result: [CLLocationCoordinate2D] = []
        for i in 0..<coords.count {
            if cumulative[i] <= target {
                result.append(coords[i])
            } else {
                // Boundary segment: interpolate the tip between i-1 and i.
                let prevDist = cumulative[i - 1]
                let segLength = cumulative[i] - prevDist
                let t = segLength > 0 ? (target - prevDist) / segLength : 0
                result.append(RouteGeometry.interpolate(from: coords[i - 1], to: coords[i], t: t))
                break
            }
        }
        // A target landing exactly on the last vertex returns the whole line.
        return result
    }

    /// Ease-out cubic — fast start, gentle settle. Matches the spec's
    /// "slight ease-out for delight" without a CAMediaTimingFunction dependency.
    static func easeOut(_ t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        let inv = 1 - clamped
        return 1 - inv * inv * inv
    }
}

/// Traces the line on from start to destination as `animationProgress` goes from 0 to 1.
class RouteDrawRenderer: RouteLineRenderer {

    var animationProgress: CGFloat = 1.0 {
        didSet {
            guard oldValue != animationProgress else { return }
            setNeedsDisplay()
        }
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let progress = animationProgress
        guard progress < 1 else {
            drawWholeLine(mapRect, zoomScale: zoomScale, in: context)
            return
        }

        let visible = RouteDrawGeometry.partialPath(
            coords: coords,
            cumulative: cumulative,
            progress: Double(progress)
        )
        guard visible.count >= 2 else { return }

        let path = CGMutablePath()
        path.addLines(between: visible.map { point(for: MKMapPoint($0)) })
        let width = strokeWidth(in: context, zoomScale: zoomScale)
        stroke(path, color: casingColor, width: casingWidth(for: width), in: context)
        stroke(path, color: lineColor, width: width, in: context)
    }
}

/// The active route. The driven part is dimmed; the road ahead is drawn as two solid edges
/// around a translucent center, so MapKit's traffic colors show through the line.
final class NavRouteRenderer: RouteDrawRenderer {
    static let traveledAlpha: CGFloat = 0.3
    static let centerAlpha: CGFloat = 0.35
    static let centerShare: CGFloat = 0.5

    /// Meters driven from the start of the line. Moves on one renderer for the whole drive, so
    /// the line is never taken down and rebuilt.
    var traveledDistance: Double = 0 {
        didSet {
            guard oldValue != traveledDistance, coords.count >= 2 else { return }
            setNeedsDisplay(rect(from: min(oldValue, traveledDistance), to: max(oldValue, traveledDistance)))
        }
    }

    private func rect(from start: Double, to end: Double) -> MKMapRect {
        let low = Int(position(atDistance: start))
        let high = min(coords.count - 1, Int(position(atDistance: end)) + 1)
        var rect = MKMapRect.null
        for index in low...high {
            rect = rect.union(MKMapRect(origin: MKMapPoint(coords[index]), size: MKMapSize(width: 1, height: 1)))
        }
        let margin = 50 * MKMapPointsPerMeterAtLatitude(coords[low].latitude)
        return rect.insetBy(dx: -margin, dy: -margin)
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard animationProgress >= 1 else {
            super.draw(mapRect, zoomScale: zoomScale, in: context)
            return
        }
        let width = strokeWidth(in: context, zoomScale: zoomScale)
        let casing = casingWidth(for: width)
        let split = position(atDistance: traveledDistance)
        let end = Double(coords.count - 1)
        let color = lineColor

        if let driven = visiblePath(from: 0, to: split, in: mapRect, margin: casing, zoomScale: zoomScale) {
            stroke(driven, color: color.withAlphaComponent(Self.traveledAlpha), width: width, in: context)
        }
        guard let ahead = visiblePath(from: split, to: end, in: mapRect, margin: casing, zoomScale: zoomScale) else {
            return
        }
        let center = width * Self.centerShare
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        stroke(ahead, color: casingColor, width: casing, in: context)
        stroke(ahead, color: color, width: width, in: context)
        context.setBlendMode(.clear)
        stroke(ahead, color: .black, width: center, in: context)
        context.endTransparencyLayer()
        context.restoreGState()
        stroke(ahead, color: color.withAlphaComponent(Self.centerAlpha), width: center, in: context)
    }
}
