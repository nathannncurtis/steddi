import Foundation

/// Wording for speech: distances in the bands a person would say, and road text the synthesizer reads correctly.
enum SpokenText {

    /// "now", "In 400 feet", "In a quarter mile", "In 1 and a half miles", "In 12 miles".
    static func distancePhrase(meters: Double, unit: MeasurementUnit = .current) -> String {
        guard let amount = distanceAmount(meters: meters, unit: unit) else { return "Now" }
        return "In \(amount)"
    }

    /// The bare amount ("400 feet", "a quarter mile"), or nil when the maneuver is close enough to say "now".
    static func distanceAmount(meters: Double, unit: MeasurementUnit = .current) -> String? {
        let distance = max(0, meters)
        switch unit {
        case .miles:
            let feet = distance * 3.28084
            if feet < 100 { return nil }
            if feet < 950 {
                let step: Double = feet < 300 ? 50 : 100
                return "\(Int(max(100, (feet / step).rounded() * step))) feet"
            }
            if feet <= 1150 { return "1,000 feet" }
            let miles = distance / unit.metersPerUnit
            if miles < 0.375 { return "a quarter mile" }
            if miles < 0.625 { return "half a mile" }
            if miles < 0.875 { return "three quarters of a mile" }
            if miles < 1.25 { return "1 mile" }
            if miles < 1.75 { return "1 and a half miles" }
            return "\(Int(miles.rounded())) miles"
        case .kilometers:
            if distance < 30 { return nil }
            if distance < 950 {
                let step: Double = distance < 100 ? 10 : (distance < 300 ? 50 : 100)
                return "\(Int((distance / step).rounded() * step)) meters"
            }
            let km = distance / 1000
            if km < 1.25 { return "1 kilometer" }
            if km < 1.75 { return "1 and a half kilometers" }
            return "\(Int(km.rounded())) kilometers"
        }
    }

    /// A length of road for "Continue on X for ...": "31 miles", "half a mile".
    static func stretchPhrase(meters: Double, unit: MeasurementUnit = .current) -> String {
        distanceAmount(meters: meters, unit: unit) ?? (unit == .miles ? "100 feet" : "30 meters")
    }

    private static let suffixes: [String: String] = [
        "st": "Street", "ave": "Avenue", "blvd": "Boulevard", "rd": "Road", "dr": "Drive",
        "ln": "Lane", "ct": "Court", "pl": "Place", "pkwy": "Parkway", "hwy": "Highway",
        "fwy": "Freeway", "expy": "Expressway", "cir": "Circle", "ter": "Terrace", "trl": "Trail",
        "sq": "Square", "tpke": "Turnpike",
    ]

    private static let compass: [String: String] = [
        "n": "North", "s": "South", "e": "East", "w": "West",
        "ne": "Northeast", "nw": "Northwest", "se": "Southeast", "sw": "Southwest",
    ]

    /// Expands street suffixes, compass letters and route shields so they are read as words.
    static func normalize(_ text: String) -> String {
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var out: [String] = []
        for (index, word) in words.enumerated() {
            let trailing = word.last.map { ",.;".contains($0) } == true ? String(word.last!) : ""
            let core = trailing.isEmpty ? word : String(word.dropLast())
            let key = core.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let isLast = index == words.count - 1
            let isUpperOrCapitalized = core.first?.isUppercase == true

            if let shield = expandShield(core) {
                out.append(shield + trailing)
            } else if key == "dr", isUpperOrCapitalized, startsName(words, at: index), !nextIsNotAName(words, after: index) {
                out.append("Doctor" + trailing)
            } else if let full = suffixes[key], isUpperOrCapitalized, index > 0,
                      key != "st" || isLast || nextIsNotAName(words, after: index) {
                out.append(full + trailing)
            } else if key == "st", isUpperOrCapitalized {
                out.append("Saint" + trailing)
            } else if let direction = compass[key], core == core.uppercased(), words.count > 1,
                      !isLetteredStreet(words, at: index) {
                out.append(direction + trailing)
            } else {
                out.append(word)
            }
        }
        return out.joined(separator: " ")
    }

    private static func nextIsNotAName(_ words: [String], after index: Int) -> Bool {
        guard index + 1 < words.count else { return true }
        let next = words[index + 1]
        let key = next.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,"))
        if compass[key] != nil || key == "toward" || key == "then" || key == "and" { return true }
        return next.first?.isLowercase == true
    }

    private static func startsName(_ words: [String], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = words[index - 1]
        return previous.first?.isLowercase == true || (compass[previous.lowercased()] != nil && previous == previous.uppercased())
    }

    private static func isStreetType(_ words: [String], at index: Int) -> Bool {
        guard words.indices.contains(index) else { return false }
        let word = words[index].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
        return suffixes[word] != nil || suffixes.values.contains { $0.lowercased() == word }
    }

    /// "E Street" and "Avenue N" are named by a letter; "N Court St" and "5th Ave N" are directions.
    private static func isLetteredStreet(_ words: [String], at index: Int) -> Bool {
        if isStreetType(words, at: index + 1), !isStreetType(words, at: index + 2), startsName(words, at: index) { return true }
        return index > 0 && isStreetType(words, at: index - 1) && startsName(words, at: index - 1)
            && (index + 1 >= words.count || words[index + 1].first?.isLowercase == true)
    }

    private static func expandShield(_ word: String) -> String? {
        guard let dash = word.firstIndex(of: "-") else { return nil }
        let prefix = String(word[..<dash])
        let number = String(word[word.index(after: dash)...])
        guard !number.isEmpty, number.first?.isNumber == true,
              prefix.count <= 2, !prefix.isEmpty, prefix == prefix.uppercased(),
              prefix.allSatisfy(\.isLetter) else { return nil }
        switch prefix {
        case "I": return "I \(number)"
        case "US": return "U S \(number)"
        case "SR": return "State Route \(number)"
        case "CR": return "County Road \(number)"
        default: return "Highway \(number)"
        }
    }

    /// Lowercases the first letter so an instruction can follow a distance phrase.
    static func midSentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        if text.hasPrefix("I ") || text.hasPrefix("U S ") { return text }
        return first.lowercased() + text.dropFirst()
    }
}
