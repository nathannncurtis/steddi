import Testing
import CoreLocation
@testable import Steddi

@Suite("Why there is no position")
struct LocationProblemTests {

    @Test("Each kind of missing access has its own reason; full access has none")
    func reasons() {
        func problem(_ status: CLAuthorizationStatus, reduced: Bool = false) -> LocationProblem? {
            LocationProblem.access(status, isReducedAccuracy: reduced)
        }
        #expect(problem(.denied) == .off)
        #expect(problem(.denied, reduced: true) == .off)
        #expect(problem(.restricted) == .restricted)
        #expect(problem(.notDetermined) == .notAsked)
        #expect(problem(.authorizedWhenInUse, reduced: true) == .approximate)
        #expect(problem(.authorizedWhenInUse) == nil)
        #expect(problem(.authorizedAlways) == nil)
    }

    @Test("Only a real wait says to try again; the rest say what to do on the iPhone")
    func wording() {
        for problem in [LocationProblem.off, .restricted, .notAsked, .approximate] {
            for text in [problem.message, problem.shortMessage] {
                #expect(text.contains("iPhone"))
                #expect(!text.lowercased().contains("try again"))
            }
            #expect(problem.shortMessage.count < problem.message.count)
        }
        #expect(LocationProblem.waiting.message == "Your location is not available yet. Try again in a moment.")
    }
}
