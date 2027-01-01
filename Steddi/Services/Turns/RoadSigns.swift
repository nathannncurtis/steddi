import Foundation

/// Road names, route numbers and sign text in the form the banner and the voice use.
enum RoadSigns {

    /// Freeways go by number, every other road by name.
    static func title(of edge: EdgeIndex, in graph: RoadGraph) -> String? {
        guard let label = graph.label(of: edge) else { return nil }
        let name = first(label.name), ref = first(label.ref).map(routeNumber)
        return graph.edges[Int(edge)].attrs.contains(.isMotorway) ? ref ?? name : name ?? ref
    }

    /// "I 80 East" reads as "I-80 East".
    static func routeNumber(_ ref: String) -> String {
        ref.replacingOccurrences(of: #"^([A-Z]{1,2}) (?=\d)"#, with: "$1-", options: .regularExpression)
    }

    /// A ramp that serves several exits is mapped as "42A;42B".
    static func exitNumber(_ label: EdgeLabel?) -> String? {
        let numbers = parts(label?.exitNumber)
        guard let first = numbers.first, let last = numbers.last else { return nil }
        return first == last ? first : "\(first)-\(last)"
    }

    static func destinationRoad(_ label: EdgeLabel?) -> String? {
        first(label?.destinationRef).map(routeNumber)
    }

    /// At most two places, as signs with more are too long to say.
    static func destination(_ label: EdgeLabel?) -> String? {
        let places = parts(label?.destination)
        return places.isEmpty ? nil : places.prefix(2).map(routeNumber).joined(separator: " and ")
    }

    static func isSameRoad(_ a: EdgeIndex, _ b: EdgeIndex, in graph: RoadGraph) -> Bool {
        if graph.edges[Int(a)].osmWayID == graph.edges[Int(b)].osmWayID { return true }
        guard let one = graph.label(of: a), let other = graph.label(of: b) else { return false }
        return !Set(parts(one.name)).isDisjoint(with: parts(other.name))
            || !Set(parts(one.ref)).isDisjoint(with: parts(other.ref))
    }

    private static func first(_ text: String?) -> String? { parts(text).first }

    private static func parts(_ text: String?) -> [String] {
        (text ?? "").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
