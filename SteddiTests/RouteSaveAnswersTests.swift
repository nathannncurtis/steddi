import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("When to ask about saving the way driven")
struct RouteSaveAnswersTests {
    private let road = TestRoad.bend
    private let otherRoad = TestRoad([
        TestRoad.bend.at(0),
        RouteGeometry.offsetCoordinate(TestRoad.bend.at(0), distanceMeters: 5000, bearingDegrees: 90),
        TestRoad.bend.at(TestRoad.bend.length),
    ])
    private let commute = UUID()
    private let defaults = UserDefaults(suiteName: "answers.\(UUID().uuidString)") ?? .standard
    private let today = Date(timeIntervalSince1970: 1_800_000_000)

    private func day(_ number: Double) -> Date { today.addingTimeInterval(number * 86_400) }

    private func asks(
        _ road: TestRoad, on number: Double, drive: UUID = UUID(), saved: Bool = false,
        direction: CommuteDirection = .originToDestination, detour: ZoneDetour? = nil
    ) -> Bool {
        RouteSaveAnswers(defaults: defaults).shouldAsk(
            about: road.drive(startingAt: day(number)), driveID: drive, commuteID: commute, direction: direction,
            hasSavedRoute: saved, detour: detour, now: day(number)
        )
    }

    private func zone(_ name: String?, hours: TimeWindow? = nil) -> ZoneSnapshot {
        ZoneSnapshot(
            id: UUID(), name: name, geometry: .circle(center: road.at(5000), radiusMeters: 200), timeWindow: hours
        )
    }

    @Test("After a no it asks once more, when that way was driven three more times, and then stops")
    func noIsRemembered() {
        let answers = RouteSaveAnswers(defaults: defaults)
        let first = UUID(), second = UUID()
        let asked = asks(road, on: 0, drive: first)
        #expect(asked)
        answers.declined(driveID: first, now: day(0.1))
        let soon = [asks(road, on: 1), asks(road, on: 2)]
        #expect(soon == [false, false])
        let again = asks(road, on: 3, drive: second)
        #expect(again)
        answers.declined(driveID: second, now: day(3.1))
        let later = (4...12).map { asks(road, on: Double($0)) }
        #expect(!later.contains(true))
    }

    @Test("A no is for that way and that direction only")
    func noIsForOneWay() {
        let first = UUID()
        _ = asks(road, on: 0, drive: first)
        RouteSaveAnswers(defaults: defaults).declined(driveID: first, now: day(0.1))
        let same = asks(road, on: 1)
        let back = asks(road, on: 1, direction: .destinationToOrigin)
        let other = asks(otherRoad, on: 1)
        #expect(!same)
        #expect(back)
        #expect(other)
    }

    @Test("Three drives spread over more than 30 days do not bring the question back")
    func drivesTooFarApart() {
        let first = UUID()
        _ = asks(road, on: 0, drive: first)
        RouteSaveAnswers(defaults: defaults).declined(driveID: first, now: day(0.1))
        let spread = [asks(road, on: 1), asks(road, on: 20), asks(road, on: 40)]
        #expect(spread == [false, false, false])
    }

    @Test("Swiping the page away twice is a no; a question that was never seen is not")
    func swipes() {
        let answers = RouteSaveAnswers(defaults: defaults)
        for number in [0.0, 1.0] {
            let unseen = UUID()
            let asked = asks(road, on: number, drive: unseen)
            #expect(asked)
            answers.swipedAway(driveID: unseen, now: day(number))
        }
        for number in [2.0, 3.0] {
            let seen = UUID()
            let asked = asks(road, on: number, drive: seen)
            #expect(asked)
            answers.seen(driveID: seen)
            answers.swipedAway(driveID: seen, now: day(number))
        }
        let after = asks(road, on: 4)
        #expect(!after)
    }

    @Test("With a saved route it asks once the same other way comes up twice in 14 days")
    func besideSavedRoute() {
        let first = asks(road, on: 0, saved: true)
        let late = asks(road, on: 15, saved: true)
        let other = asks(otherRoad, on: 16, saved: true)
        let second = asks(road, on: 17, saved: true)
        #expect(!first)
        #expect(!late)
        #expect(!other)
        #expect(second)
    }

    @Test("Planning by hand is no answer, and a saved way starts over")
    func setAsideAndSaved() {
        let answers = RouteSaveAnswers(defaults: defaults)
        let first = UUID(), second = UUID()
        _ = asks(road, on: 0, drive: first)
        answers.setAside(driveID: first)
        let next = asks(road, on: 1, drive: second)
        #expect(next)
        answers.declined(driveID: second, now: day(1.1))
        answers.saved(road.line, driveID: nil, commuteID: commute, direction: .originToDestination)
        let fresh = asks(road, on: 2)
        #expect(fresh)
    }

    @Test("The road given because of a school's hours is not asked about; one the driver found is")
    func timedZone() throws {
        let school = zone("School", hours: TimeWindow(daysOfWeek: [2, 3, 4, 5, 6], startHour: 7, endHour: 9))
        let detour = try #require(ZoneDetour(around: [school], line: road.line))
        let given = asks(road, on: 0, detour: detour)
        let own = asks(otherRoad, on: 0, detour: detour)
        #expect(!given)
        #expect(own)
    }

    @Test("The way around a zone that is always on is asked about once, by name")
    func lastingZone() throws {
        let answers = RouteSaveAnswers(defaults: defaults)
        let school = zone("School zone")
        let detour = try #require(ZoneDetour(around: [school], line: road.line))
        let unseen = UUID(), seen = UUID()
        let first = asks(road, on: 0, drive: unseen, saved: true, detour: detour)
        let second = asks(road, on: 1, drive: seen, saved: true, detour: detour)
        #expect(first)
        #expect(second)
        #expect(answers.zoneNames(driveID: seen) == "School zone")
        answers.seen(driveID: seen)
        let third = asks(road, on: 2, saved: true, detour: detour)
        let back = asks(road, on: 2, saved: true, direction: .destinationToOrigin, detour: detour)
        #expect(!third)
        #expect(back)
        #expect(ArrivalNotificationService.zoneQuestion(around: "School zone", to: "Work")
            == "Make the way around School zone your usual route to Work?")
    }

    @Test("A deleted commute takes its answers along")
    func forgetsCommute() {
        let first = UUID()
        _ = asks(road, on: 0, drive: first)
        let answers = RouteSaveAnswers(defaults: defaults)
        answers.declined(driveID: first, now: day(0.1))
        answers.forget(commuteID: commute)
        let after = asks(road, on: 1)
        #expect(after)
    }

    @Test("The page says what a yes does")
    func savingNote() {
        #expect(PostArrivalSheet.savingNote(hasSavedRoute: false) == "You'll be guided this way on this commute.")
        #expect(PostArrivalSheet.savingNote(hasSavedRoute: true)
            == "This becomes your first choice. Your old route stays as the second.")
    }

    @Test("Not Now is not marked as a delete")
    func notNowIsNotRed() {
        #expect(ArrivalNotificationService.shared.category.actions.allSatisfy { !$0.options.contains(.destructive) })
    }
}

@Suite("The line on the save page")
struct RoutePreviewLineTests {
    private let road = TestRoad.bend

    private func length(_ piece: RoutePreviewLine.Piece) -> Double {
        RouteGeometry.cumulativeDistances(piece.coordinates).last ?? 0
    }

    @Test("The doubtful stretches are cut out, and looking again goes from one to the next and around")
    func pieces() {
        let line = RoutePreviewLine(road.line, doubtful: [1000...2000, 4500...5500])
        #expect(line.pieces.map(\.isDoubtful) == [false, true, false, true, false])
        #expect(abs(line.pieces.reduce(0) { $0 + length($1) } - road.length) < 1)
        #expect(line.pieces[3].coordinates.count == 3)
        #expect(line.stretch(look: 0) == nil)
        let looks = [1, 2, 3].compactMap { line.stretch(look: $0)?.coordinates.first.map(road.along) }
        #expect(looks.map { ($0 / 100).rounded() * 100 } == [1000, 4500, 1000])
    }

    @Test("With no gap the line is one piece and there is nothing to look at")
    func noGap() {
        let line = RoutePreviewLine(road.line, doubtful: [])
        #expect(line.pieces.count == 1)
        #expect(line.stretch(look: 1) == nil)
    }
}
