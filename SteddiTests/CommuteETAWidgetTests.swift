import Testing
import Foundation
@testable import Steddi

// CommuteETAEntry lives in the SteddiWidget extension target; the file is also a
// member of this test target's compile sources so the staleness/liveness logic
// can be unit-tested directly (no `@testable import` of the extension).

// MARK: - Widget Staleness / Liveness

/// Guards the widget's defense against a phantom "Navigating" pill with a
/// finished/stale ETA after an OOM/watchdog kill mid-drive. When the app is
/// killed without running any teardown, the App Group keeps `isNavigating == true`
/// with a frozen near-arrival ETA until the next app launch reconciles it. The
/// widget must NOT present that dead session as live; it bounds liveness on the
/// recency of the last live ETA write rather than trusting the flag.
@Suite("CommuteETAEntry staleness / liveness")
struct CommuteETAWidgetStalenessTests {

    // Fixed reference instant so timestamp math is deterministic.
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    /// A navigating entry whose ETA was written moments ago is a real live drive.
    @Test("Fresh navigating entry is live and not stale")
    func freshNavigatingIsLive() {
        let entry = CommuteETAEntry(
            date: now,
            commuteName: "Work",
            etaMinutes: 12,
            destinationName: "Office",
            isNavigating: true,
            etaUpdatedAt: now.addingTimeInterval(-30)   // 30s ago — live cadence
        )
        #expect(entry.isLiveNavigating == true)
        #expect(entry.isStale == false)
    }

    /// THE BUG: navigating flag still set, but the last live ETA write is old —
    /// the session was killed mid-drive and never torn down. It must be treated
    /// as NOT live (no "Navigating" pill) without waiting for the next app launch.
    /// The core guarantee is `isLiveNavigating == false`; a write a few minutes
    /// old (past the navigating window but still inside the broader idle freshness
    /// window) is no longer presented as a live drive.
    @Test("Stale navigating entry (old ETA write) is treated as not-live")
    func staleNavigatingIsNotLive() {
        let entry = CommuteETAEntry(
            date: now,
            commuteName: "Work",
            etaMinutes: 1,                              // frozen near-arrival ETA
            destinationName: "Office",
            isNavigating: true,
            etaUpdatedAt: now.addingTimeInterval(-10 * 60)   // 10 min ago — dead session
        )
        #expect(entry.isLiveNavigating == false)
    }

    /// THE STALE-BUT-SHOWN BAND: a navigating entry whose ETA write has aged past
    /// the navigating-staleness window but is still inside the broader idle
    /// freshness window (e.g. 10 min after an OOM/watchdog kill). The live pill is
    /// already retired (`isLiveNavigating == false`), but without this guarantee the
    /// frozen near-arrival ETA would render as a plain current number with NO
    /// "as of …" qualifier for up to ~27 min. It must be flagged stale the moment it
    /// stops being live so the qualifier shows and it's never presented as fresh.
    @Test("Not-live navigating entry inside the idle freshness window is still stale (qualified)")
    func staleNavigatingInsideFreshnessWindowIsStale() {
        // Sweep the whole band: just past the live window through just inside the
        // idle freshness window. Every point must be qualified as stale.
        for ageSeconds in [3 * 60 + 1, 5 * 60, 10 * 60, 20 * 60, 29 * 60] {
            let entry = CommuteETAEntry(
                date: now,
                commuteName: "Work",
                etaMinutes: 2,                          // frozen near-arrival ETA
                destinationName: "Office",
                isNavigating: true,
                etaUpdatedAt: now.addingTimeInterval(-Double(ageSeconds))
            )
            #expect(entry.isLiveNavigating == false, "age \(ageSeconds)s: pill must be retired")
            #expect(entry.isStale == true, "age \(ageSeconds)s: stale-but-shown ETA must be qualified, not presented as fresh")
        }
    }

    /// A navigating flag whose last write is older than the broader freshness
    /// window is BOTH not-live AND stale — it falls through the live-nav guard to
    /// the normal staleness path and is labeled last-known rather than presented
    /// as a live current ETA.
    @Test("Long-stale navigating entry is not-live and stale")
    func longStaleNavigatingIsStale() {
        let entry = CommuteETAEntry(
            date: now,
            commuteName: "Work",
            etaMinutes: 1,
            destinationName: "Office",
            isNavigating: true,
            etaUpdatedAt: now.addingTimeInterval(-40 * 60)   // 40 min — past freshness too
        )
        #expect(entry.isLiveNavigating == false)
        #expect(entry.isStale == true)
    }

    /// A navigating flag with NO timestamp at all can't be proven live, so it's
    /// not presented as a live drive either.
    @Test("Navigating entry with no ETA timestamp is not live")
    func navigatingNoTimestampIsNotLive() {
        let entry = CommuteETAEntry(
            date: now,
            commuteName: "Work",
            etaMinutes: 2,
            destinationName: "Office",
            isNavigating: true,
            etaUpdatedAt: nil
        )
        #expect(entry.isLiveNavigating == false)
        #expect(entry.isStale == true)
    }

    /// Exactly at the navigating-staleness boundary the session is still honored
    /// as live (the boundary is inclusive); just past it, it is not.
    @Test("Liveness boundary is inclusive at the threshold, dead just past it")
    func livenessBoundary() {
        let atBoundary = CommuteETAEntry(
            date: now, commuteName: "W", etaMinutes: 5, destinationName: "O",
            isNavigating: true, etaUpdatedAt: now.addingTimeInterval(-3 * 60)   // == window
        )
        #expect(atBoundary.isLiveNavigating == true)

        let pastBoundary = CommuteETAEntry(
            date: now, commuteName: "W", etaMinutes: 5, destinationName: "O",
            isNavigating: true, etaUpdatedAt: now.addingTimeInterval(-3 * 60 - 1)
        )
        #expect(pastBoundary.isLiveNavigating == false)
    }

    /// A fresh idle (not-navigating) ETA is never "live navigating" but is also
    /// not stale — it remains a valid pre-drive glance.
    @Test("Fresh idle entry is not live-navigating and not stale")
    func freshIdleIsNotStale() {
        let entry = CommuteETAEntry(
            date: now,
            commuteName: "Work",
            etaMinutes: 25,
            destinationName: "Office",
            isNavigating: false,
            etaUpdatedAt: now.addingTimeInterval(-60)
        )
        #expect(entry.isLiveNavigating == false)
        #expect(entry.isStale == false)
    }
}

@Suite("CommuteETAEntry wording")
struct CommuteETAWidgetWordingTests {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    private func entry(
        minutes: Int? = 25, isNavigating: Bool = false, age: TimeInterval = 60, isSavedTime: Bool = false,
        leavesIn: TimeInterval? = 0
    ) -> CommuteETAEntry {
        CommuteETAEntry(
            date: now, commuteName: "Work", etaMinutes: minutes, destinationName: "Office",
            isNavigating: isNavigating, etaUpdatedAt: now.addingTimeInterval(-age), isSavedTime: isSavedTime,
            leaving: leavesIn.map { DateInterval(start: now.addingTimeInterval($0), duration: 2 * 3600) }
        )
    }

    @Test("Hours before the driver leaves, the widget says when it checked and not to leave now")
    func leaveNowOnlyNearTheDeparture() {
        #expect(entry(leavesIn: 3600).arrivalDate == nil)
        #expect(entry(leavesIn: 3600).checkedDate == now.addingTimeInterval(-60))
        #expect(entry(leavesIn: nil).arrivalDate == nil)
        #expect(entry(leavesIn: 0).checkedDate == nil)
        let turns = entry(leavesIn: 420).timeline(until: now.addingTimeInterval(15 * 60))
        #expect(turns.first { $0.arrivalDate != nil }?.date == now.addingTimeInterval(420))
    }

    @Test("With no traffic answer, the saved time is not passed off as live")
    func savedTime() {
        let saved = entry(minutes: 24, isSavedTime: true)
        #expect(saved.durationText == "about 24 min")
        #expect(saved.arrivalDate == nil)
        #expect(saved.checkedDate == nil)
    }

    @Test("What was left of a killed drive is not shown as the next commute")
    func deadDriveHidesMinutes() {
        #expect(entry(minutes: 2, isNavigating: true, age: 600).durationText == nil)
        #expect(entry(minutes: 2, isNavigating: true, age: 30).durationText == "2 min")
        #expect(entry(minutes: 75).durationText == "1 hr 15 min")
    }

    @Test("Arrival counts from now before a drive and from the last ETA during one")
    func arrival() {
        #expect(entry().arrivalDate == now.addingTimeInterval(25 * 60))
        #expect(entry(isNavigating: true).arrivalDate == now.addingTimeInterval(24 * 60))
        #expect(entry(age: 45 * 60).arrivalDate == nil)
    }

    @Test("The timeline refreshes the arrival time and turns stale on time")
    func timeline() {
        let entries = entry(age: 20 * 60).timeline(until: now.addingTimeInterval(15 * 60))
        #expect(entries.map { $0.date.timeIntervalSince(now) } == [0, 300, 600, 601])
        #expect(entries.map(\.isStale) == [false, false, false, true])
    }

    @Test("The widget words a drive time as the driving screen does", arguments: [1, 59, 60, 95, 120, 605])
    func sameDuration(minutes: Int) {
        #expect(entry(minutes: minutes).durationText == NavigationAttributes.ContentState.duration(minutes: minutes))
    }

    @Test("A drive to a searched place is not called a commute, and its name goes when the drive ends")
    func searchedPlace() {
        func place(minutes: Int?, isNavigating: Bool) -> CommuteETAEntry {
            CommuteETAEntry(
                date: now, commuteName: "", etaMinutes: minutes, destinationName: "Museum",
                isNavigating: isNavigating, etaUpdatedAt: isNavigating ? now : nil
            )
        }
        #expect(place(minutes: 12, isNavigating: true).title == "Navigating")
        #expect(place(minutes: 12, isNavigating: true).shownDestination == "Museum")
        #expect(place(minutes: nil, isNavigating: false).title == "Commute")
        #expect(place(minutes: nil, isNavigating: false).shownDestination == nil)
    }

    @Test("Yesterday's drive time is not shown under a clock time that reads as today's")
    func anotherDay() {
        #expect(entry(age: 25 * 3600).durationText == nil)
        #expect(entry(age: 25 * 3600).shownDestination == nil)
    }

    @Test("A live drive is read again before the widget settles on it being over")
    func liveRefresh() {
        #expect(entry(isNavigating: true, age: 60).nextRefresh == now.addingTimeInterval(121))
        #expect(entry(isNavigating: true, age: 600).nextRefresh == now.addingTimeInterval(3600))
        #expect(entry().nextRefresh == now.addingTimeInterval(3600))
    }
}
