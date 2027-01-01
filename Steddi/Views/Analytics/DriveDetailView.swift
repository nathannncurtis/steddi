import SwiftUI
import SwiftData
import Charts
import MapKit

/// One drive: where, when and how long at once, then its speed chart and map once the recording is read.
struct DriveDetailView: View {
    let record: DriveRecord
    let onDelete: () -> Void

    private static let chartHeight: CGFloat = 220
    private static let mapHeight: CGFloat = 200

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var deletion: DeletionRequest?
    /// Reading a drive after its delete is saved crashes, so the page stops drawing it first.
    @State private var isDeleted = false
    @State private var detail: DriveDetail?
    @State private var isSavingRoute = false
    @State private var isPlanning = false
    @State private var plansInstead = false
    @AppStorage("steddi.units") private var unitsRaw: String = MeasurementUnit.miles.rawValue

    private var units: MeasurementUnit {
        MeasurementUnit(rawValue: unitsRaw) ?? .miles
    }

    var body: some View {
        if isDeleted {
            Color.clear
        } else {
            page
        }
    }

    private var page: some View {
        ScrollView {
            VStack(spacing: 20) {
                header
                statsGrid
                speedChartSection
                mapSection
                saveAsRoute
            }
            .padding()
        }
        .background(SteddiTheme.surfacePrimary)
        .navigationTitle("Drive")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Delete Drive", systemImage: "trash", role: .destructive) {
                    deletion = record.deletionRequest
                }
            }
        }
        .confirmsDeletion(of: $deletion) { _ in
            isDeleted = true
            dismiss()
            onDelete()
        }
        .task {
            guard detail == nil else { return }
            await readDetail()
        }
        .sheet(isPresented: $isSavingRoute, onDismiss: {
            if plansInstead { isPlanning = true }
            plansInstead = false
            Task { await readDetail() }
        }) {
            PostArrivalSheet(drive: record) { _ in plansInstead = true }
                .presentationDetents([.large])
        }
        .fullScreenCover(isPresented: $isPlanning, onDismiss: { Task { await readDetail() } }) {
            if let commute = record.associatedCommute {
                RoutePlannerView(commute: commute, direction: record.direction)
                    .keepsPageOpen()
            }
        }
    }

    private func readDetail() async {
        detail = await AnalyticsService.driveDetail(id: record.id, container: modelContext.container)
    }

    @ViewBuilder
    private var saveAsRoute: some View {
        if detail?.canBecomeRoute == true {
            Button {
                isSavingRoute = true
            } label: {
                Text("Save as route")
                    .font(SteddiTheme.heading(16))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.steddiPrimary)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(record.title)
                .font(SteddiTheme.heading(24))
                .foregroundStyle(SteddiTheme.textPrimary)
            Text(record.startedAt.formatted(date: .complete, time: .omitted))
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
            Text(record.endedEarly == true ? "\(timesText) \u{00B7} ended early" : timesText)
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
            SteadyLine()
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var timesText: String {
        guard let end = record.endedAt, end > record.startedAt else {
            return record.startedAt.formatted(date: .omitted, time: .shortened)
        }
        return (record.startedAt..<end).formatted(.interval.hour().minute())
    }

    // MARK: - Stats

    private var statsGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        let slow = record.trafficDurationSeconds ?? 0
        let isHeavy = DriveMeasure.isHeavy(slow: slow, driving: record.drivingSeconds)
        return VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: columns, spacing: 12) {
                StatCard(
                    value: AnalyticsFormat.duration(seconds: record.drivingSeconds),
                    label: "Driving", icon: "clock"
                )
                if slow >= AggregateStatsCards.leastSlowSeconds {
                    StatCard(
                        value: AnalyticsFormat.duration(seconds: slow),
                        label: "Slow or stopped", icon: "car.rear.waves.up",
                        tint: isHeavy ? SteddiTheme.warmRedText : SteddiTheme.textPrimary
                    )
                }
                StatCard(
                    value: speedText(record.averageSpeedMps),
                    label: "Avg speed", unit: AnalyticsFormat.speedUnit(units), icon: "gauge.with.needle"
                )
                StatCard(
                    value: speedText(record.maxSpeedMps),
                    label: "Top speed", unit: AnalyticsFormat.speedUnit(units), icon: "speedometer"
                )
            }
            if let detail, detail.stoppedSeconds > 0 {
                Text("plus \(AnalyticsFormat.duration(seconds: detail.stoppedSeconds)) stopped")
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textSecondary)
            }
        }
    }

    private func speedText(_ mps: Double?) -> String {
        mps.map { AnalyticsFormat.speedValue(mps: $0, unit: units) } ?? AggregateStatsCards.dash
    }

    // MARK: - Speed Chart

    private var speedChartSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Speed")
                .font(SteddiTheme.heading(18))
                .foregroundStyle(SteddiTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 8) {
                Group {
                    if let detail {
                        if detail.speedPoints.count >= 2 { speedChart(detail) } else { chartPlaceholder }
                    } else {
                        ProgressView().tint(SteddiTheme.accent)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: Self.chartHeight)
                ChartKey(color: SteddiTheme.warmRed.opacity(0.4), label: "Slow or stopped")
                    .opacity(detail?.slowRanges.isEmpty == false ? 1 : 0)
                    .accessibilityHidden(detail?.slowRanges.isEmpty != false)
            }
            .padding(16)
            .background {
                RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                    .fill(SteddiTheme.surfaceSecondary)
            }
        }
    }

    private func speedChart(_ detail: DriveDetail) -> some View {
        Chart {
            ForEach(Array(detail.slowRanges.enumerated()), id: \.offset) { _, range in
                RectangleMark(
                    xStart: .value("From", range.lowerBound / 60),
                    xEnd: .value("To", max(range.upperBound, range.lowerBound + 10) / 60)
                )
                .foregroundStyle(SteddiTheme.warmRed.opacity(0.13))
            }

            ForEach(detail.speedPoints) { point in
                LineMark(
                    x: .value("Minutes", point.offsetSeconds / 60),
                    y: .value("Speed", displaySpeed(point.speedMps))
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(SteddiTheme.accent)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))

                AreaMark(
                    x: .value("Minutes", point.offsetSeconds / 60),
                    y: .value("Speed", displaySpeed(point.speedMps))
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(
                    LinearGradient(
                        colors: [SteddiTheme.accent.opacity(0.25), SteddiTheme.accent.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
            }

            if let avg = record.averageSpeedMps {
                RuleMark(y: .value("Average", displaySpeed(avg)))
                    .foregroundStyle(SteddiTheme.textMuted.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .annotation(position: .topTrailing, alignment: .trailing) {
                        Text("avg")
                            .font(SteddiTheme.mono(10))
                            .foregroundStyle(SteddiTheme.textMuted)
                    }
            }
        }
        .chartXAxisLabel("min", alignment: .trailing)
        .chartYAxisLabel(AnalyticsFormat.speedUnit(units))
        .chartXAxis {
            AxisMarks { _ in
                AxisGridLine().foregroundStyle(SteddiTheme.textMuted.opacity(0.15))
                AxisValueLabel().foregroundStyle(SteddiTheme.textSecondary)
            }
        }
        .chartYAxis {
            AxisMarks { _ in
                AxisGridLine().foregroundStyle(SteddiTheme.textMuted.opacity(0.15))
                AxisValueLabel().foregroundStyle(SteddiTheme.textSecondary)
            }
        }
    }

    private var chartPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.slash")
                .font(SteddiTheme.text(28))
                .foregroundStyle(SteddiTheme.textMuted)
            Text("Nothing was recorded on this drive")
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
        }
    }

    private func displaySpeed(_ mps: Double) -> Double {
        switch units {
        case .miles: return mps * 2.23694
        case .kilometers: return mps * 3.6
        }
    }

    // MARK: - Route Map

    @ViewBuilder
    private var mapSection: some View {
        if detail == nil || (detail?.routeSamples.count ?? 0) >= 2 {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Route")
                        .font(SteddiTheme.heading(18))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Spacer()
                    speedLegend
                }
                Group {
                    if let detail {
                        SpeedColoredRouteMap(samples: detail.routeSamples)
                    } else {
                        SteddiTheme.surfaceSecondary.overlay { ProgressView().tint(SteddiTheme.accent) }
                    }
                }
                .frame(height: Self.mapHeight)
                .clipShape(RoundedRectangle(cornerRadius: SteddiTheme.radiusCard))
                .allowsHitTesting(false)
            }
        }
    }

    private var speedLegend: some View {
        HStack(spacing: 10) {
            ChartKey(color: SteddiTheme.warmRed, label: "Slow")
            ChartKey(color: SpeedColoredRouteMap.movingColor.color, label: "Moving")
            ChartKey(color: SteddiTheme.sage, label: "Fast")
        }
    }
}

// MARK: - Speed-Colored Route Map

/// Read-only map thumbnail whose polyline is colored by speed band:
/// warm red (stopped/slow), gray (moving), sage (free flow).
struct SpeedColoredRouteMap: UIViewRepresentable {
    let samples: [DriveDetail.RouteSample]

    /// Above this is free flow (~35 mph).
    static let fastThresholdMps = 15.6

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = ThemedMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(
            traffic: false,
            poiFilter: .excludingAll
        )
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.isScrollEnabled = false
        mapView.isZoomEnabled = false
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false

        addSegments(to: mapView)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {}

    private func addSegments(to mapView: MKMapView) {
        // Group consecutive samples into same-band segments. Each segment
        // shares one coordinate with its neighbor so the line is continuous.
        var segmentCoords: [CLLocationCoordinate2D] = []
        var segmentBand: Int?
        var boundingRect = MKMapRect.null

        func flush() {
            guard segmentCoords.count >= 2, let band = segmentBand else { return }
            let polyline = MKPolyline(coordinates: segmentCoords, count: segmentCoords.count)
            polyline.title = "\(band)"
            mapView.addOverlay(polyline)
            boundingRect = boundingRect.union(polyline.boundingMapRect)
        }

        for sample in samples {
            let band = Self.band(for: sample.speedMps)
            if band != segmentBand {
                if let last = segmentCoords.last {
                    flush()
                    segmentCoords = [last]
                } else {
                    segmentCoords = []
                }
                segmentBand = band
            }
            segmentCoords.append(sample.coordinate)
        }
        flush()

        if let start = samples.first?.coordinate, let end = samples.last?.coordinate {
            mapView.addAnnotations([RouteEnd(.start, at: start), RouteEnd(.end, at: end)])
        }

        if !boundingRect.isNull {
            mapView.setVisibleMapRect(
                boundingRect,
                edgePadding: UIEdgeInsets(top: 24, left: 24, bottom: 24, right: 24),
                animated: false
            )
        }
    }

    /// Never the driver's color, which can be the green of "Fast" or close to the red of "Slow".
    static let movingColor = RGBColor(0.50, 0.50, 0.53)

    static func band(for speedMps: Double) -> Int {
        if speedMps < DriveMeasure.slowSpeed { return 0 }
        if speedMps < fastThresholdMps { return 1 }
        return 2
    }

    private final class RouteEnd: NSObject, MKAnnotation {
        enum Kind { case start, end }
        let kind: Kind
        let coordinate: CLLocationCoordinate2D
        var title: String? { kind == .start ? "Start" : "End" }

        init(_ kind: Kind, at coordinate: CLLocationCoordinate2D) {
            self.kind = kind
            self.coordinate = coordinate
            super.init()
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let mark = annotation as? RouteEnd else { return nil }
            let view = MKAnnotationView(annotation: mark, reuseIdentifier: nil)
            let symbol = mark.kind == .start ? "circle.circle.fill" : NavigationAttributes.arrivalSymbol
            view.image = UIImage(
                systemName: symbol,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: mark.kind == .start ? 15 : 24, weight: .semibold)
            )?.withTintColor(.label, renderingMode: .alwaysOriginal)
            view.displayPriority = .required
            if mark.kind == .end { view.centerOffset = CGPoint(x: 0, y: -(view.image?.size.height ?? 0) * 0.35) }
            view.accessibilityLabel = mark.title
            return view
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: polyline)
            switch polyline.title {
            case "0": renderer.strokeColor = UIColor(SteddiTheme.warmRed)
            case "2": renderer.strokeColor = UIColor(SteddiTheme.sage)
            default: renderer.strokeColor = SpeedColoredRouteMap.movingColor.uiColor
            }
            renderer.lineWidth = 4
            renderer.lineCap = .round
            return renderer
        }
    }
}
