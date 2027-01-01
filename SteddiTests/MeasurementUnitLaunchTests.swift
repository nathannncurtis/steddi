import Testing
import Foundation
@testable import Steddi

@Suite("Units at first launch")
struct MeasurementUnitLaunchTests {

    private func chosen(stored: String? = nil, system: Locale.MeasurementSystem, hasHistory: Bool) -> String? {
        let suite = "units-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return nil }
        defer { defaults.removePersistentDomain(forName: suite) }
        if let stored { defaults.set(stored, forKey: MeasurementUnit.defaultsKey) }
        MeasurementUnit.chooseAtLaunch(in: defaults, system: system) { hasHistory }
        return defaults.string(forKey: MeasurementUnit.defaultsKey)
    }

    @Test("A new phone follows the iPhone's setting; a pick or saved drives keep what they have")
    func firstLaunch() {
        #expect(chosen(system: .metric, hasHistory: false) == "kilometers")
        #expect(chosen(system: .us, hasHistory: false) == "miles")
        #expect(chosen(system: .uk, hasHistory: false) == "miles")
        #expect(chosen(system: .metric, hasHistory: true) == "miles")
        #expect(chosen(stored: "miles", system: .metric, hasHistory: false) == "miles")
        #expect(chosen(stored: "kilometers", system: .us, hasHistory: true) == "kilometers")
    }
}
