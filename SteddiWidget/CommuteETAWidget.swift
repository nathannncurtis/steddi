import WidgetKit
import SwiftUI

/// App Group keys written by NavigationStateManager (kept in sync there).
private enum WidgetKeys {
    static let commuteName = "widget.commuteName"
    static let destinationName = "widget.destinationName"
    static let destinationZone = "widget.destinationZone"
    static let isNavigating = "widget.isNavigating"
    static let etaMinutes = "widget.etaMinutes"
    static let etaUpdatedAt = "widget.etaUpdatedAt"
    static let etaIsSaved = "widget.etaIsSaved"
    static let leavingFrom = "widget.leavingFrom"
    static let leavingUntil = "widget.leavingUntil"
}

private let etaFreshnessWindow: TimeInterval = 30 * 60

/// A live drive rewrites its ETA constantly, so an older one means the app was killed mid-drive.
private let navigatingStalenessWindow: TimeInterval = 3 * 60

struct CommuteETAEntry: TimelineEntry {
    let date: Date
    let commuteName: String
    let etaMinutes: Int?
    let destinationName: String
    let isNavigating: Bool
    let etaUpdatedAt: Date?
    var destinationZone: TimeZone? = nil

    /// The arrival on the driver's clock, and on the destination's when that differs.
    var arrivalText: String? {
        arrivalDate.map { ArrivalText.text($0, there: destinationZone) }
    }
    /// The saved route's own time, with no traffic in it.
    var isSavedTime = false
    /// Around the time the driver leaves; nil when that is not known.
    var leaving: DateInterval? = nil

    var isLiveNavigating: Bool {
        guard isNavigating, let updated = etaUpdatedAt else { return false }
        return date.timeIntervalSince(updated) <= navigatingStalenessWindow
    }

    /// Whether the ETA must be labeled as last-known. A drive that stopped updating is stale at once.
    var isStale: Bool {
        if isLiveNavigating { return false }
        if isNavigating { return true }
        guard let updated = etaUpdatedAt else { return true }
        return date.timeIntervalSince(updated) > etaFreshnessWindow
    }

    /// The minutes worth showing. What was left of a drive that died is not the next commute's time,
    /// and "as of 5:10 PM" would read as today's when it is from another day.
    var shownMinutes: Int? {
        if isNavigating && !isLiveNavigating { return nil }
        if isStale, let updated = etaUpdatedAt, !Calendar.current.isDate(updated, inSameDayAs: date) { return nil }
        return etaMinutes
    }

    /// A drive to a place that is not a commute has no commute name.
    var title: String {
        if !commuteName.isEmpty { return commuteName }
        return isLiveNavigating ? "Navigating" : "Commute"
    }

    /// The place belongs to the time shown; without one it is where the last drive went.
    var shownDestination: String? {
        guard !destinationName.isEmpty, isLiveNavigating || shownMinutes != nil else { return nil }
        return destinationName
    }

    /// Shown in place of the drive time.
    var emptyText: String {
        isLiveNavigating ? "On the way" : "Open Steddi for the drive time"
    }

    /// A live drive is read again when it would turn stale: the app keeps the time it was written
    /// current, but asks for a new timeline only when the minutes change. Between drives the app asks
    /// for one whenever it has news, and iOS allows only 40 to 70 reloads a day.
    var nextRefresh: Date {
        guard isLiveNavigating, let updated = etaUpdatedAt else { return date.addingTimeInterval(60 * 60) }
        return min(date.addingTimeInterval(15 * 60), updated.addingTimeInterval(navigatingStalenessWindow + 1))
    }

    private var showsSavedTime: Bool { isSavedTime && !isNavigating }

    var durationText: String? {
        guard let minutes = shownMinutes else { return nil }
        let rest = minutes % 60
        let time = minutes < 60
            ? "\(minutes) min"
            : rest == 0 ? "\(minutes / 60) hr" : "\(minutes / 60) hr \(rest) min"
        return showsSavedTime ? "about \(time)" : time
    }

    /// When the driver gets there: from the live drive's ETA, or by leaving at this entry's time.
    var arrivalDate: Date? {
        guard !isStale, let minutes = shownMinutes, let updated = etaUpdatedAt else { return nil }
        if !isNavigating {
            guard !isSavedTime, let leaving, leaving.contains(date) else { return nil }
        }
        return (isNavigating ? updated : date).addingTimeInterval(Double(minutes) * 60)
    }

    /// When the time was checked, for one that isn't about leaving now.
    var checkedDate: Date? {
        guard durationText != nil, arrivalDate == nil, !showsSavedTime else { return nil }
        return etaUpdatedAt
    }

    func at(_ newDate: Date) -> CommuteETAEntry {
        CommuteETAEntry(
            date: newDate, commuteName: commuteName, etaMinutes: etaMinutes,
            destinationName: destinationName, isNavigating: isNavigating, etaUpdatedAt: etaUpdatedAt,
            destinationZone: destinationZone,
            isSavedTime: isSavedTime, leaving: leaving
        )
    }

    /// This entry, one every five minutes while the ETA is current so "leave now" stays true, one just
    /// past the moment it stops being current, and one at midnight, when it is from another day.
    func timeline(until end: Date) -> [CommuteETAEntry] {
        var dates: Set<Date> = [date]
        if let updated = etaUpdatedAt {
            let window = isNavigating ? navigatingStalenessWindow : etaFreshnessWindow
            let crossing = updated.addingTimeInterval(window + 1)
            for offset in stride(from: 0, to: min(end, crossing).timeIntervalSince(date), by: 5 * 60) {
                dates.insert(date.addingTimeInterval(offset))
            }
            if crossing > date { dates.insert(crossing) }
        }
        if let midnight = Calendar.current.dateInterval(of: .day, for: date)?.end, midnight < end {
            dates.insert(midnight)
        }
        if !isNavigating, let leaving {
            for change in [leaving.start, leaving.end.addingTimeInterval(1)] where change > date && change < end {
                dates.insert(change)
            }
        }
        return dates.sorted().map { at($0) }
    }
}

struct CommuteETAProvider: TimelineProvider {
    private let defaults = UserDefaults(suiteName: "group.to.nathancurtis.steddi")

    func placeholder(in context: Context) -> CommuteETAEntry {
        CommuteETAEntry(date: .now, commuteName: "Work", etaMinutes: 35, destinationName: "Office", isNavigating: false, etaUpdatedAt: .now, leaving: DateInterval(start: .now.addingTimeInterval(-60), duration: 60 * 60))
    }

    func getSnapshot(in context: Context, completion: @escaping (CommuteETAEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CommuteETAEntry>) -> Void) {
        let entry = currentEntry()
        let end = entry.date.addingTimeInterval(60 * 60)
        completion(Timeline(entries: entry.timeline(until: end), policy: .after(entry.nextRefresh)))
    }

    private func currentEntry() -> CommuteETAEntry {
        let eta = defaults?.integer(forKey: WidgetKeys.etaMinutes) ?? 0
        let updatedRaw = defaults?.double(forKey: WidgetKeys.etaUpdatedAt) ?? 0
        let from = defaults?.double(forKey: WidgetKeys.leavingFrom) ?? 0
        let until = defaults?.double(forKey: WidgetKeys.leavingUntil) ?? 0

        return CommuteETAEntry(
            date: .now,
            commuteName: defaults?.string(forKey: WidgetKeys.commuteName) ?? "",
            // 0 is the writer's "cleared" value.
            etaMinutes: eta > 0 ? eta : nil,
            destinationName: defaults?.string(forKey: WidgetKeys.destinationName) ?? "",
            isNavigating: defaults?.bool(forKey: WidgetKeys.isNavigating) ?? false,
            etaUpdatedAt: updatedRaw > 0 ? Date(timeIntervalSince1970: updatedRaw) : nil,
            destinationZone: defaults?.string(forKey: WidgetKeys.destinationZone).flatMap(TimeZone.init(identifier:)),
            isSavedTime: defaults?.bool(forKey: WidgetKeys.etaIsSaved) ?? false,
            leaving: from > 0 && until >= from
                ? DateInterval(start: Date(timeIntervalSince1970: from), end: Date(timeIntervalSince1970: until))
                : nil
        )
    }
}

struct CommuteETAWidget: Widget {
    let kind: String = "CommuteETAWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CommuteETAProvider()) { entry in
            CommuteETAView(entry: entry)
                .fitsFixedCard()
                .containerBackground(SharedAccent.background, for: .widget)
        }
        .configurationDisplayName("Next Commute")
        .description("Drive time to your next commute, and when you'd arrive.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct CommuteETAView: View {
    let entry: CommuteETAEntry

    @Environment(\.widgetFamily) var family

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "car.fill")
                    .foregroundStyle(SharedAccent.color)
                    .accessibilityHidden(true)
                Text(entry.title)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if entry.isLiveNavigating, !entry.commuteName.isEmpty, family == .systemMedium {
                    Text("Navigating")
                        .growingFont(12, .semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(SharedAccent.color.opacity(0.35), in: Capsule())
                }
            }
            .growingFont(14, .semibold)

            Spacer(minLength: 0)

            if let duration = entry.durationText {
                Text(duration)
                    .growingFont(family == .systemMedium ? 40 : 32, .bold, like: .largeTitle)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(entry.isStale ? 0.6 : 1))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } else {
                Text(entry.emptyText)
                    .growingFont(15, .medium)
                    .foregroundStyle(.white.opacity(0.8))
            }

            timing
                .growingFont(13, .medium)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            if let destination = entry.shownDestination {
                Text("to \(destination)")
                    .growingFont(13)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var timing: some View {
        if let arrival = entry.arrivalText {
            if entry.isNavigating {
                Text("Arrive \(arrival)")
            } else if family == .systemSmall {
                Text("Leave now, \(arrival)")
            } else {
                Text("Leave now, arrive \(arrival)")
            }
        } else if let checked = entry.checkedDate {
            Text("as of \(checked, style: .time)")
        }
    }
}
