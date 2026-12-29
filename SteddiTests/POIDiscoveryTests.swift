import Testing
import Foundation
import CoreLocation
@testable import Steddi

// MARK: - ReviewURLs

@Suite("ReviewURLs")
@MainActor
struct ReviewURLsTests {
    private let pier = CLLocationCoordinate2D(latitude: 37.808, longitude: -122.409)

    private func query(_ url: URL) throws -> [String: String] {
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test("Yelp searches for the name at the address")
    func yelp() throws {
        let url = try #require(ReviewURLs.yelpSearchURL(name: "Pier 39", address: "Beach St, San Francisco, CA"))
        #expect(url.scheme == "https")
        #expect(url.host() == "www.yelp.com")
        #expect(try query(url) == ["find_desc": "Pier 39", "find_loc": "Beach St, San Francisco, CA"])
    }

    @Test("Google Maps searches for the name and address together")
    func google() throws {
        let url = try #require(ReviewURLs.googleMapsURL(name: "Pier 39", address: "Beach St, San Francisco, CA"))
        #expect(url.scheme == "https")
        #expect(url.host() == "www.google.com")
        #expect(try query(url) == ["api": "1", "query": "Pier 39, Beach St, San Francisco, CA"])
    }

    @Test("A place without a name is found by its address")
    func noName() throws {
        let url = try #require(ReviewURLs.googleMapsURL(name: "", address: "Beach St"))
        #expect(try query(url)["query"] == "Beach St")
    }

    @Test("Any name and address survive the link", arguments: [
        "Tom & Jerry's #1 Café?", "Rock+Roll A/B", "a=b%20c", "Café 北京 🍕"
    ])
    func specialCharacters(text: String) throws {
        let yelp = try #require(ReviewURLs.yelpSearchURL(name: text, address: text))
        #expect(try query(yelp) == ["find_desc": text, "find_loc": text])
        #expect(!yelp.absoluteString.contains("+"))
        let google = try #require(ReviewURLs.googleMapsURL(name: text, address: text))
        #expect(try query(google)["query"] == "\(text), \(text)")
    }

    @Test("Apple Maps gets a named pin at the exact position")
    func apple() {
        let item = ReviewURLs.appleMapsItem(name: "Pier 39", coordinate: pier)
        #expect(item.name == "Pier 39")
        #expect(item.location.coordinate.latitude == pier.latitude)
        #expect(item.location.coordinate.longitude == pier.longitude)
    }

    @Test("A saved address is used as it is")
    func savedAddress() async {
        let address = await ReviewURLs.address(saved: "Beach St", name: "Pier 39", coordinate: pier) { _ in
            Issue.record("A saved address needs no lookup")
            return nil
        }
        #expect(address == "Beach St")
    }

    @Test("Without a usable address, the place's own position is looked up", arguments: [nil, "", "Pier 39"] as [String?])
    func missingAddress(saved: String?) async {
        var asked: [CLLocationCoordinate2D] = []
        let address = await ReviewURLs.address(saved: saved, name: "Pier 39", coordinate: pier) {
            asked.append($0)
            return "Beach St, San Francisco, CA"
        }
        #expect(address == "Beach St, San Francisco, CA")
        #expect(asked.map(\.latitude) == [pier.latitude])
        #expect(asked.map(\.longitude) == [pier.longitude])
    }

    @Test("No address anywhere means no link, not a link to somewhere else", arguments: [nil, ""] as [String?])
    func noAddress(found: String?) async {
        let address = await ReviewURLs.address(saved: nil, name: "Pier 39", coordinate: pier) { _ in found }
        #expect(address == nil)
    }
}

// MARK: - PlaceCategory

@Suite("PlaceCategory")
struct PlaceCategoryTests {

    @Test("category(for:) maps known keys and falls back to other")
    func lookup() {
        #expect(PlaceCategory.category(for: "home") == .home)
        #expect(PlaceCategory.category(for: "gas_station") == .gasStation)
        #expect(PlaceCategory.category(for: "") == .other)
        #expect(PlaceCategory.category(for: "not_a_real_category") == .other)
    }

    @Test("Every category has a non-empty symbol and display name")
    func metadata() {
        for category in PlaceCategory.allCategories {
            #expect(!category.symbol.isEmpty)
            #expect(!category.displayName.isEmpty)
            #expect(category.key == category.rawValue)
        }
    }

    @Test("gas_station key uses underscore form")
    func gasStationKey() {
        #expect(PlaceCategory.gasStation.key == "gas_station")
    }

    @Test("iconOptions promotes the category symbol to the front, de-duplicated")
    func iconOptionsLead() {
        let options = PlaceCategory.iconOptions(for: .gym)
        #expect(options.first?.symbol == PlaceCategory.gym.symbol)
        // No duplicate of the lead symbol later in the list.
        let leadCount = options.filter { $0.symbol == PlaceCategory.gym.symbol }.count
        #expect(leadCount == 1)
    }

    @Test("iconOptions(for: nil) returns the full set unmodified")
    func iconOptionsNil() {
        let options = PlaceCategory.iconOptions(for: nil)
        #expect(options.count == PlaceCategory.allCases.count)
    }

    @Test("Every category round-trips through key and category(for:)")
    func keyRoundTrip() {
        for category in PlaceCategory.allCases {
            #expect(PlaceCategory.category(for: category.key) == category)
        }
    }

    @Test("Category raw values are unique")
    func uniqueRawValues() {
        let raws = PlaceCategory.allCases.map(\.rawValue)
        #expect(Set(raws).count == raws.count)
    }

    @Test("inferred(fromIcon:) results always resolve back to that category")
    func inferredResolves() {
        for category in PlaceCategory.allCases {
            // The category's own symbol must infer back to itself (so a pin
            // saved with the default icon migrates to the matching category).
            if let inferred = PlaceCategory.inferred(fromIcon: category.symbol) {
                #expect(inferred == category)
            }
        }
    }

    @Test("inferred(fromIcon:) returns nil for an unknown symbol")
    func inferredUnknownNil() {
        #expect(PlaceCategory.inferred(fromIcon: "sparkles") == nil)
        #expect(PlaceCategory.inferred(fromIcon: "") == nil)
    }

    @Test("iconOptions for a category contains every category symbol exactly once")
    func iconOptionsCoverage() {
        for category in PlaceCategory.allCases {
            let symbols = PlaceCategory.iconOptions(for: category).map(\.symbol)
            #expect(symbols.count == PlaceCategory.allCases.count)
            #expect(Set(symbols).count == symbols.count) // no duplicates
            // Promotion does not drop any category symbol.
            for c in PlaceCategory.allCases {
                #expect(symbols.contains(c.symbol))
            }
        }
    }

    @Test("allCategories matches allCases order")
    func allCategoriesOrder() {
        #expect(PlaceCategory.allCategories == PlaceCategory.allCases)
    }
}

// MARK: - Category Migration

@Suite("PinnedLocationCategoryMigration")
struct CategoryMigrationTests {

    @Test("Known icons infer the right category key")
    func knownIcons() {
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "house.fill") == "home")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "building.2.fill") == "work")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "figure.run") == "gym")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "cart.fill") == "grocery")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "cup.and.saucer.fill") == "cafe")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "fork.knife") == "restaurant")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "cross.fill") == "hospital")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "book.fill") == "school")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "airplane") == "airport")
    }

    @Test("Unknown icon falls back to other")
    func unknownIcon() {
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "sparkles") == "other")
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "") == "other")
    }

    @Test("mappin default icon maps to other")
    func defaultIcon() {
        #expect(PinnedLocationCategoryMigration.inferredKey(forIcon: "mappin.circle.fill") == "other")
    }

    @Test("Inferred key always resolves back to a valid category")
    func roundTrip() {
        let icons = ["house.fill", "building.2.fill", "figure.run", "sparkles", "airplane", ""]
        for icon in icons {
            let key = PinnedLocationCategoryMigration.inferredKey(forIcon: icon)
            // No key should resolve to a non-other fallback unexpectedly — but
            // every key must be a real category.
            #expect(PlaceCategory(rawValue: key) != nil)
        }
    }

    @Test("Each category's default symbol migrates to its own key")
    func defaultSymbolMigrates() {
        for category in PlaceCategory.allCases {
            let key = PinnedLocationCategoryMigration.inferredKey(forIcon: category.symbol)
            #expect(key == category.key)
        }
    }

    @Test("Inferred key is never empty")
    func neverEmpty() {
        for icon in ["", "sparkles", "house.fill", "🚗", "fork.knife"] {
            #expect(!PinnedLocationCategoryMigration.inferredKey(forIcon: icon).isEmpty)
        }
    }
}

// MARK: - PinnedLocation model

@Suite("PinnedLocation category")
struct PinnedLocationCategoryTests {

    @Test("New pin defaults to other category")
    func defaultCategory() {
        let pin = PinnedLocation(name: "X", latitude: 1, longitude: 2)
        #expect(pin.category == PlaceCategory.other.key)
        #expect(pin.resolvedCategory == .other)
    }

    @Test("Explicit category is stored and resolved")
    func explicitCategory() {
        let pin = PinnedLocation(name: "Gym", latitude: 1, longitude: 2, category: PlaceCategory.gym.key)
        #expect(pin.category == "gym")
        #expect(pin.resolvedCategory == .gym)
    }

    @Test("Empty stored category resolves to other (legacy pin)")
    func legacyEmpty() {
        let pin = PinnedLocation(name: "Legacy", latitude: 1, longitude: 2)
        pin.category = ""
        #expect(pin.resolvedCategory == .other)
    }
}
