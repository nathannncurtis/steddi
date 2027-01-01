import CoreLocation
import Foundation
import Testing
@testable import Steddi

// MARK: - OnboardingCoordinator (beat flow + selection state)

@MainActor
@Suite("OnboardingCoordinator")
struct OnboardingCoordinatorTests {

    @Test("Starts on the hero beat")
    func startsOnHero() {
        let c = OnboardingCoordinator(offersSpotify: true)
        #expect(c.currentBeat == .hero)
    }

    @Test("Advance walks the beats in CaseIterable order")
    func advanceWalksInOrder() {
        let c = OnboardingCoordinator(offersSpotify: true)
        #expect(c.currentBeat == .hero)
        #expect(c.advance() == true)
        #expect(c.currentBeat == .routeRules)
        #expect(c.advance() == true)
        #expect(c.currentBeat == .turnByTurn)
        #expect(c.advance() == true)
        #expect(c.currentBeat == .theme)
        #expect(c.advance() == true)
        #expect(c.currentBeat == .permissions)
        #expect(c.advance() == true)
        #expect(c.currentBeat == .music)
        #expect(c.advance() == true)
        #expect(c.currentBeat == .emergency)
    }

    @Test("Without a Spotify client ID in the build there is no music beat")
    func noMusicBeat() {
        let c = OnboardingCoordinator(offersSpotify: false)
        #expect(c.beats == [.hero, .routeRules, .turnByTurn, .theme, .permissions, .emergency])
        while c.advance() { #expect(c.currentBeat != .music) }
        #expect(c.currentBeat == .emergency)
    }

    @Test("Advance on the last beat returns false and stays put")
    func advancePastEndReturnsFalse() {
        let c = OnboardingCoordinator(offersSpotify: true)
        c.skipToCompletion() // jump to the final beat
        #expect(c.currentBeat == .emergency)
        #expect(c.advance() == false)
        #expect(c.currentBeat == .emergency)
    }

    @Test("hasNextBeat is true until the final beat")
    func hasNextBeatGate() {
        let c = OnboardingCoordinator(offersSpotify: true)
        #expect(c.hasNextBeat == true)            // hero
        _ = c.advance(); #expect(c.hasNextBeat)   // routeRules
        _ = c.advance(); #expect(c.hasNextBeat)   // turnByTurn
        _ = c.advance(); #expect(c.hasNextBeat)   // theme
        _ = c.advance(); #expect(c.hasNextBeat)   // permissions
        _ = c.advance(); #expect(c.hasNextBeat)   // music
        _ = c.advance()                           // emergency
        #expect(c.hasNextBeat == false)
    }

    @Test("skipToCompletion lands on the final beat")
    func skipToCompletion() {
        let c = OnboardingCoordinator(offersSpotify: true)
        c.skipToCompletion()
        #expect(c.currentBeat == OnboardingCoordinator.OnboardingBeat.allCases.last)
        #expect(c.currentBeat == .emergency)
    }

    // MARK: - Skip gating

    @Test("Every beat allows Skip except permissions")
    func skipGating() {
        #expect(OnboardingCoordinator.OnboardingBeat.hero.allowsSkip)
        #expect(OnboardingCoordinator.OnboardingBeat.routeRules.allowsSkip)
        #expect(OnboardingCoordinator.OnboardingBeat.turnByTurn.allowsSkip)
        #expect(OnboardingCoordinator.OnboardingBeat.theme.allowsSkip)
        #expect(OnboardingCoordinator.OnboardingBeat.permissions.allowsSkip == false)
        #expect(OnboardingCoordinator.OnboardingBeat.music.allowsSkip)
        #expect(OnboardingCoordinator.OnboardingBeat.emergency.allowsSkip)
    }

    // MARK: - Autoplay gating

    @Test("Only the two showcase pages turn by themselves, page 2 after 8 seconds and page 3 after 6")
    func pagesThatTurn() {
        for beat in OnboardingCoordinator.OnboardingBeat.allCases {
            switch beat {
            case .routeRules: #expect(beat.dwell == 8)
            case .turnByTurn: #expect(beat.dwell == 6)
            default: #expect(beat.dwell == nil)
            }
        }
    }

    @Test("The clock counts only time with the app in front, and a touch stops it for good")
    func clock() {
        let c = OnboardingCoordinator(offersSpotify: true)
        c.startClock(canAutoplay: true)
        #expect(c.autoplayProgress == nil)
        c.advance()
        c.startClock(canAutoplay: true)
        #expect(!c.tick(by: 4))
        c.isAppActive = false
        #expect(!c.tick(by: 60))
        #expect(c.autoplayProgress == 0.5)
        c.isAppActive = true
        #expect(!c.tick(by: 3))
        #expect(c.tick(by: 1))

        c.startClock(canAutoplay: true)
        c.stopClock()
        #expect(!c.tick(by: 60))
        #expect(c.autoplayProgress == nil)
        c.startClock(canAutoplay: false)
        #expect(!c.tick(by: 60))
    }

    @Test("After a page turns by itself, the bottom button waits 0.7 seconds")
    func bottomButtonWaits() {
        let c = OnboardingCoordinator(offersSpotify: true)
        let now = Date()
        #expect(c.bottomButtonWorks(at: now))
        c.pageTurnedItself(at: now)
        #expect(!c.bottomButtonWorks(at: now.addingTimeInterval(0.6)))
        #expect(c.bottomButtonWorks(at: now.addingTimeInterval(0.7)))
    }

    @Test("A swipe back shows the page before, and stays on the first one")
    func goingBack() {
        let c = OnboardingCoordinator(offersSpotify: false)
        #expect(!c.goBack())
        #expect(c.currentBeat == .hero)
        c.advance()
        c.advance()
        #expect(c.goBack())
        #expect(c.currentBeat == .routeRules)
    }

    // MARK: - Done

    @Test("Closing the app after Skip or Get Started does not start setup over")
    func interruptedAfterTheTap() throws {
        let name = "setup-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        OnboardingCoordinator.completeInterruptedSetup(in: defaults)
        #expect(!defaults.bool(forKey: "hasCompletedOnboarding"))
        OnboardingCoordinator.markFinished(in: defaults)
        #expect(!defaults.bool(forKey: "hasCompletedOnboarding"), "The tip page is still on screen")
        OnboardingCoordinator.completeInterruptedSetup(in: defaults)
        #expect(defaults.bool(forKey: "hasCompletedOnboarding"))

        defaults.set(false, forKey: "hasCompletedOnboarding")
        OnboardingCoordinator.completeInterruptedSetup(in: defaults)
        #expect(!defaults.bool(forKey: "hasCompletedOnboarding"), "A reset still starts setup over")
    }

    @Test("Setup's last animation ends on Home's search field")
    func landsOnTheSearchField() {
        #expect(HomeTopBar.top(below: 59) == 59)
        #expect(HomeTopBar.top(below: 0) == 20)
        #expect(HomeTopBar.buttonsWidth == 112)
    }

    // MARK: - Location

    private func onLocationPage() -> OnboardingCoordinator {
        let c = OnboardingCoordinator(offersSpotify: false)
        while c.currentBeat != .permissions { c.advance() }
        return c
    }

    @Test("The location page waits for iOS's answer and moves on by itself only after a yes")
    func locationYes() {
        let c = onLocationPage()
        #expect(c.primaryLabel == "Continue")
        #expect(!c.continueFromLocation(.notDetermined))
        #expect(c.locationStep == .waiting)
        #expect(!c.locationAnswered(.notDetermined))
        #expect(c.locationAnswered(.authorizedWhenInUse))
    }

    @Test("After a no, the location page stays and offers Next")
    func locationNo() {
        let c = onLocationPage()
        #expect(!c.continueFromLocation(.notDetermined))
        #expect(!c.locationAnswered(.denied))
        #expect(c.locationStep == .refused)
        #expect(c.primaryLabel == "Next")
        #expect(c.continueFromLocation(.denied))
        #expect(c.locationAnswered(.authorizedWhenInUse), "Allowed in Settings after all")
    }

    @Test("With an answer from before, Continue just moves on", arguments: [
        CLAuthorizationStatus.denied, .restricted, .authorizedWhenInUse, .authorizedAlways
    ])
    func locationAlreadyAnswered(_ status: CLAuthorizationStatus) {
        let c = onLocationPage()
        #expect(!c.locationAnswered(status))
        #expect(c.continueFromLocation(status))
    }

    // MARK: - Primary button label

    @Test("Only the final beat's primary reads Get Started")
    func primaryLabel() {
        #expect(OnboardingCoordinator.OnboardingBeat.hero.primaryLabel == "Next")
        #expect(OnboardingCoordinator.OnboardingBeat.routeRules.primaryLabel == "Next")
        #expect(OnboardingCoordinator.OnboardingBeat.turnByTurn.primaryLabel == "Next")
        #expect(OnboardingCoordinator.OnboardingBeat.theme.primaryLabel == "Next")
        #expect(OnboardingCoordinator.OnboardingBeat.permissions.primaryLabel == "Next")
        #expect(OnboardingCoordinator.OnboardingBeat.music.primaryLabel == "Next")
        #expect(OnboardingCoordinator.OnboardingBeat.emergency.primaryLabel == "Get Started")
    }

    // MARK: - Selection defaults

    @Test("Theme defaults to a sane mode and accent")
    func selectionDefaults() {
        let c = OnboardingCoordinator(offersSpotify: true)
        // Accent mirrors the current stored accent; theme mirrors current mode.
        #expect(SteddiTheme.AccentOption.allCases.contains(c.selectedAccent))
        #expect(ThemeModeEx.allCases.contains(c.selectedTheme))
    }

    // MARK: - Adversarial edge cases

    @Test("Beat order is exactly hero → routeRules → turnByTurn → theme → permissions → music → emergency")
    func beatOrderIsStable() {
        // primaryLabel and skipToCompletion both lean on this order; pin it so a
        // future reorder can't silently move "Get Started" off the last beat.
        // The showpiece leads with the showcase beats (soul before asks) and
        // promotes theme (delight) ahead of permissions.
        #expect(OnboardingCoordinator.OnboardingBeat.allCases == [.hero, .routeRules, .turnByTurn, .theme, .permissions, .music, .emergency])
        #expect(OnboardingCoordinator.OnboardingBeat.allCases.first == .hero)
        #expect(OnboardingCoordinator.OnboardingBeat.allCases.last == .emergency)
    }

    @Test("Advancing repeatedly past the end is idempotent")
    func advancePastEndIsIdempotent() {
        let c = OnboardingCoordinator(offersSpotify: true)
        c.skipToCompletion()
        #expect(c.advance() == false)
        #expect(c.advance() == false)
        #expect(c.advance() == false)
        #expect(c.currentBeat == .emergency)
        #expect(c.hasNextBeat == false)
    }

    @Test("skipToCompletion is idempotent and never overshoots")
    func skipToCompletionIdempotent() {
        let c = OnboardingCoordinator(offersSpotify: true)
        c.skipToCompletion()
        c.skipToCompletion()
        #expect(c.currentBeat == .emergency)
    }
}
