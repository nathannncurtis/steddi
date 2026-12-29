import CoreLocation
import Foundation
import Testing
@testable import Steddi

@Suite("Emergency actions")
struct EmergencyActionsTests {
    private let place = CLLocationCoordinate2D(latitude: 40.12345, longitude: -100.5)

    @Test("Numbers from Contacts can be dialed", arguments: [
        ("(555)\u{00A0}010-0199", "5550100199"),
        ("+1 (555) 010-0199", "+15550100199"),
        ("\u{202A}+1 555 010 0199\u{202C}", "+15550100199"),
        ("555.010.0199", "5550100199")
    ])
    func cleansNumbers(typed: String, dialed: String) {
        #expect(EmergencyActions.dialable(typed) == dialed)
        #expect(EmergencyActions.callURL(typed)?.absoluteString == "tel:\(dialed)")
    }

    @Test("Text without digits can't be dialed")
    func rejectsWords() {
        #expect(EmergencyActions.dialable("Mom") == nil)
        #expect(EmergencyActions.callURL("+") == nil)
    }

    @Test("The message reads without data: coordinates first, then the link")
    func messageHasCoordinates() {
        let message = EmergencyActions.helpMessage(coordinate: place, measuredAt: nil)
        #expect(message.hasPrefix("I need help. My location: 40.12345, -100.50000"))
        #expect(message.contains("https://maps.apple.com/?ll=40.12345,-100.50000"))
    }

    @Test("An old position says when it was measured")
    func staleness() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let old = now.addingTimeInterval(-600)
        let time = old.formatted(date: .omitted, time: .shortened)
        #expect(EmergencyActions.helpMessage(coordinate: place, measuredAt: old, now: now).contains("at \(time)"))
        #expect(!EmergencyActions.helpMessage(coordinate: place, measuredAt: now, now: now).contains(" at "))
    }

    @Test("Every action still works before the first GPS fix")
    func noFix() throws {
        let message = EmergencyActions.helpMessage(coordinate: nil, measuredAt: nil)
        #expect(message.hasPrefix("I need help."))
        let text = try #require(EmergencyActions.textURL(to: "", message: message))
        #expect(text.absoluteString.hasPrefix("sms:&body=I%20need%20help"))
        #expect(EmergencyActions.nearbyURL("hospital", coordinate: nil)?.absoluteString == "maps://?q=hospital")
    }

    @Test("Nearby search opens the Maps app around the car")
    func nearbyAroundTheCar() throws {
        let url = try #require(EmergencyActions.nearbyURL("rest area", coordinate: place))
        #expect(url.scheme == "maps")
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items == [
            URLQueryItem(name: "q", value: "rest area"), URLQueryItem(name: "sll", value: "40.12345,-100.50000")
        ])
    }

    @Test("The text goes to the contact with the whole message in it")
    func textToContact() throws {
        let message = EmergencyActions.helpMessage(coordinate: place, measuredAt: nil)
        let url = try #require(EmergencyActions.textURL(to: "(555) 010-0199", message: message))
        let parts = url.absoluteString.components(separatedBy: "&body=")
        #expect(parts.count == 2)
        #expect(parts.first == "sms:5550100199")
        #expect(parts.last?.removingPercentEncoding == message)
    }

    @Test("Emergency number by region")
    func servicesNumber() {
        #expect(EmergencyActions.servicesNumber(region: "US") == "911")
        #expect(EmergencyActions.servicesNumber(region: "DE") == "112")
        #expect(EmergencyActions.servicesNumber(region: nil) == "911")
    }

    @Test("A rough position is sent as approximate, with how far off it can be")
    func roughPosition() {
        let message = EmergencyActions.helpMessage(coordinate: place, measuredAt: nil, accuracy: 4000, unit: .kilometers)
        #expect(message.hasPrefix("I need help. My approximate location, within about 4.0 km: 40.12345"))
        let exact = EmergencyActions.helpMessage(coordinate: place, measuredAt: nil, accuracy: 10, unit: .kilometers)
        #expect(exact.hasPrefix("I need help. My location: "))
    }

    @Test("The heading over the position says when it is old or rough")
    func positionTitles() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        #expect(EmergencyActions.positionTitle(measuredAt: now, accuracy: 10, now: now) == "Your location")
        #expect(EmergencyActions.positionTitle(measuredAt: now, accuracy: 4000, now: now) == "Your approximate location")
        let old = now.addingTimeInterval(-600)
        #expect(EmergencyActions.positionTitle(measuredAt: old, accuracy: 10, now: now) == "Last known location")
    }

    @Test("Every state without working location names itself and offers a way on", arguments: [
        (CLAuthorizationStatus.denied, false, "Location is off for Steddi", EmergencyLocationNotice.Fix.openSettings),
        (.restricted, false, "Location is blocked on this iPhone", .openSettings),
        (.notDetermined, false, "Steddi doesn't have your location yet", .askPermission),
        (.notDetermined, true, "Steddi doesn't have your location yet", .askPermission),
        (.authorizedWhenInUse, true, "Precise Location is off for Steddi", .openSettings)
    ])
    func locationNotice(
        status: CLAuthorizationStatus, isReduced: Bool, title: String, fix: EmergencyLocationNotice.Fix
    ) {
        for hasPosition in [false, true] {
            let notice = EmergencyLocationNotice.current(
                status: status, isReducedAccuracy: isReduced, hasPosition: hasPosition
            )
            #expect(notice?.title == title)
            #expect(notice?.fix == fix)
        }
    }

    @Test("Turned off mid-drive, the old position is not passed off as current")
    func turnedOffAfterAFix() throws {
        let notice = try #require(EmergencyLocationNotice.current(
            status: .denied, isReducedAccuracy: false, hasPosition: true
        ))
        #expect(notice.detail.contains("will not update"))
    }

    @Test("Once location is allowed the notice goes away")
    func noNoticeWhenAllowed() {
        #expect(EmergencyLocationNotice.current(
            status: .authorizedWhenInUse, isReducedAccuracy: false, hasPosition: false
        ) == nil)
    }

    @Test("Emergency stays open when the car turns off and CarPlay drops")
    @MainActor
    func survivesCarPlay() {
        let screen = DriveEmergencyScreen()
        screen.open()
        let visit = screen.visit
        #expect(screen.shown(isHost: true) == visit)
        #expect(screen.shown(isHost: false) == nil)
        screen.dismissed(isHost: false)
        #expect(screen.shown(isHost: true) == visit)
        screen.dismissed(isHost: true)
        #expect(screen.visit == nil)
    }

    @Test("Tapping SOS always opens a new visit, even if the last one never closed")
    @MainActor
    func opensAgain() {
        let screen = DriveEmergencyScreen()
        screen.open()
        let first = screen.visit
        screen.open()
        #expect(screen.visit != nil)
        #expect(screen.visit != first)
    }
}
