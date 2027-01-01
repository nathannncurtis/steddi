import SwiftUI
import SwiftData
import Charts

/// The drive history: a time range, then trends, totals, charts and the drives themselves.
/// No recording is read to draw it.
struct CommuteAnalyticsView: View {
    @Environment(\.modelContext) private var modelContext

    @State private var service = AnalyticsService()
    @State private var window: AnalyticsTimeWindow = .fourWeeks
    @State private var deletion: DeletionRequest?
    @State private var deleteFailed = false

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                windowPicker

                if service.aggregateStats?.driveCount == 0 {
                    emptyState
                } else {
                    if service.aggregateStats != nil { trendsSection }
                    statsSection
                    weekdaySection
                    trafficSection
                    drivesSection
                }
            }
            .padding()
            .animation(.easeInOut(duration: 0.2), value: window)
        }
        .background(SteddiTheme.surfacePrimary)
        .navigationTitle("Drive history")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: DriveRecord.self) { record in
            DriveDetailView(record: record) { delete(record) }
        }
        .onAppear {
            service.loadAnalytics(window: window, context: modelContext)
        }
        .onChange(of: window) { _, newWindow in
            service.show(newWindow, context: modelContext)
        }
        .confirmsDeletion(of: $deletion) { id in
            if let record = service.recentDrives.first(where: { $0.id == id }) { delete(record) }
        }
        .alert("The drive wasn't deleted", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Steddi couldn't save the change. Try again.")
        }
    }

    private func delete(_ record: DriveRecord) {
        do {
            try service.delete(record, context: modelContext)
        } catch {
            deleteFailed = true
        }
    }

    private var emptyState: some View {
        guard let last = service.lastDriveAt, let period = window.spokenName else { return AnalyticsEmptyStateView() }
        let isThisYear = Calendar.current.isDate(last, equalTo: Date(), toGranularity: .year)
        let day = Date.FormatStyle.dateTime.month(.wide).day()
        return AnalyticsEmptyStateView(
            title: "No drives in \(period)",
            message: "Your last one was \(last.formatted(isThisYear ? day : day.year()))."
        )
    }

    // MARK: - Time Window Picker

    private var windowPicker: some View {
        HStack(spacing: 4) {
            ForEach(AnalyticsTimeWindow.allCases) { option in
                Button {
                    window = option
                } label: {
                    Text(option.displayName)
                        .font(SteddiTheme.mono(13))
                        // On-fill label: the active pill is filled with the
                        // brand hue, so `onAccent` (the documented on-fill
                        // foreground) picks black/white per the accent's
                        // luminance and clears AA on every accent in every
                        // theme. Pairing onAccent with the *text-safe* `accent`
                        // fill instead would put near-black on a darkened fill
                        // and collapse to ~3.1:1 in light mode.
                        .foregroundStyle(window == option ? SteddiTheme.onAccent : SteddiTheme.textSecondary)
                        // Expand each segment to the 44pt HIG tap floor (mirrors
                        // DaysOfWeekPicker / HomeView), keeping the compact capsule
                        // look but giving a forgiving in-car tap target. The
                        // contentShape makes the full padded capsule tappable, not
                        // just the glyph.
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background {
                            if window == option {
                                Capsule().fill(SteddiTheme.accentBrand)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.spokenName.map { "Drives from \($0)" } ?? "All drives")
                .accessibilityAddTraits(window == option ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Capsule().fill(SteddiTheme.surfaceSecondary))
    }

    // MARK: - Trends

    @ViewBuilder
    private var trendsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Trends")
            if let gate = service.trendGateMessage {
                trendGateCard(gate)
            } else {
                ForEach(service.trendInsights) { insight in
                    TrendInsightCard(insight: insight)
                }
            }
        }
    }

    private func trendGateCard(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(SteddiTheme.text(20))
                .foregroundStyle(SteddiTheme.accent)
            Text(message)
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                .fill(SteddiTheme.surfaceSecondary)
        }
    }

    // MARK: - Aggregate Stats

    private var statsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("At a Glance")
            AggregateStatsCards(stats: service.aggregateStats)
        }
    }

    // MARK: - Weekday Chart

    private static var wayColors: [Color] { [SteddiTheme.accentBrand, SteddiTheme.sage] }

    @ViewBuilder
    private var weekdaySection: some View {
        let bars = service.aggregateStats?.weekdayBars ?? []
        if !bars.isEmpty {
            let calendar = Calendar.current
            let names = calendar.shortWeekdaySymbols
            chartSection(title: "Average by day") {
                VStack(alignment: .leading, spacing: 12) {
                    Chart(bars) { bar in
                        BarMark(
                            x: .value("Day", names[bar.weekday - 1]),
                            y: .value("Minutes", bar.averageMinutes)
                        )
                        .position(by: .value("Direction", "\(bar.wayIndex)"))
                        .foregroundStyle(Self.wayColors[bar.wayIndex])
                        .cornerRadius(4)
                        .accessibilityLabel("\(bar.wayLabel), \(calendar.weekdaySymbols[bar.weekday - 1])")
                        .accessibilityValue("\(Int(bar.averageMinutes.rounded())) min")
                    }
                    .chartXScale(domain: AnalyticsService.weekdayOrder(calendar).map { names[$0 - 1] })
                    .chartYAxisLabel("min")
                    .chartXAxis {
                        AxisMarks { _ in
                            AxisValueLabel().foregroundStyle(SteddiTheme.textSecondary)
                        }
                    }
                    .chartYAxis {
                        AxisMarks { _ in
                            AxisGridLine().foregroundStyle(SteddiTheme.textMuted.opacity(0.15))
                            AxisValueLabel().foregroundStyle(SteddiTheme.textSecondary)
                        }
                    }
                    .frame(height: 200)

                    ForEach(wayKey(bars), id: \.wayIndex) { bar in
                        ChartKey(color: Self.wayColors[bar.wayIndex], label: bar.wayLabel)
                    }
                }
            }
        }
    }

    private func wayKey(_ bars: [WeekdayBar]) -> [WeekdayBar] {
        Self.wayColors.indices.compactMap { index in bars.first { $0.wayIndex == index } }
    }

    // MARK: - Slow or Stopped

    @ViewBuilder
    private var trafficSection: some View {
        let data = service.trafficTimeData
        let unit = window.chartUnit
        if data.count >= 2, data.contains(where: { $0.trafficMinutes >= 0.5 }) {
            chartSection(title: unit == .day ? "Slow or stopped by day" : "Slow or stopped by week") {
                Chart(data) { point in
                    BarMark(
                        x: .value("Date", point.date, unit: unit),
                        y: .value("Minutes", point.trafficMinutes)
                    )
                    .foregroundStyle(SteddiTheme.warmRed.opacity(0.75))
                    .cornerRadius(3)
                }
                .chartYAxisLabel("min")
                .chartXAxis {
                    AxisMarks { _ in
                        AxisValueLabel().foregroundStyle(SteddiTheme.textSecondary)
                    }
                }
                .chartYAxis {
                    AxisMarks { _ in
                        AxisGridLine().foregroundStyle(SteddiTheme.textMuted.opacity(0.15))
                        AxisValueLabel().foregroundStyle(SteddiTheme.textSecondary)
                    }
                }
                .frame(height: 160)
            }
        }
    }

    // MARK: - Drives

    @ViewBuilder
    private var drivesSection: some View {
        if !service.recentDrives.isEmpty {
            LazyVStack(alignment: .leading, spacing: 12) {
                sectionHeader("Drives")
                ForEach(service.recentDrives, id: \.id) { record in
                    NavigationLink(value: record) {
                        DriveRowCard(record: record)
                    }
                    .buttonStyle(.plain)
                    .onAppear { service.loadMore(after: record) }
                    .contextMenu {
                        Button(role: .destructive) {
                            deletion = record.deletionRequest
                        } label: {
                            Label("Delete Drive", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(SteddiTheme.heading(18))
            .foregroundStyle(SteddiTheme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chartSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(title)
            content()
                .padding(16)
                .background {
                    RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                        .fill(SteddiTheme.surfaceSecondary)
                }
        }
    }
}

/// A colored dot and what it stands for, under a chart.
struct ChartKey: View {
    let color: Color
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(SteddiTheme.text(11))
                .foregroundStyle(SteddiTheme.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}
