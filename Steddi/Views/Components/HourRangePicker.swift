import SwiftUI

/// Start/end hour range selector for zone time windows. Hours are 0...23 for
/// the start and 1...24 for the end (end is exclusive), matching
/// `TimeWindow.startHour` / `TimeWindow.endHour`. A wrapping window (end <=
/// start) is annotated so the user understands it spans midnight.
struct HourRangePicker: View {
    @Binding var start: Int
    @Binding var end: Int

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("From")
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textSecondary)
                Spacer()
                Picker("Start", selection: $start) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text(TimeWindow.hourLabel(hour)).tag(hour)
                    }
                }
                .pickerStyle(.menu)
                .tint(SteddiTheme.accent)
            }

            HStack {
                Text("Until")
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textSecondary)
                Spacer()
                Picker("End", selection: $end) {
                    ForEach(1..<25, id: \.self) { hour in
                        Text(TimeWindow.hourLabel(hour)).tag(hour)
                    }
                }
                .pickerStyle(.menu)
                .tint(SteddiTheme.accent)
            }

            if end <= start {
                Text("Spans midnight into the next morning")
                    .font(SteddiTheme.body(12))
                    .foregroundStyle(SteddiTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
