import Foundation

/// One OpenStreetMap turn restriction that applies to cars. Restrictions limited to certain
/// hours count as always in force, so a route never depends on arriving outside them.
struct TurnRule: Sendable {
    let kind: String
    let from: Set<OSMNodeID>
    let to: Set<OSMNodeID>
    let viaNode: OSMNodeID?
    let viaWays: Set<OSMNodeID>

    private var isMandatory: Bool { kind.hasPrefix("only_") }
    private var isUTurn: Bool { kind.hasSuffix("u_turn") }

    init?(_ element: OverpassGraphResponse.Element) {
        guard let tags = element.tags, let members = element.members,
              tags["type"] == "restriction", let kind = Self.kind(from: tags) else { return nil }
        let exempt = (tags["except"] ?? "").lowercased().split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !exempt.contains("motorcar"), !exempt.contains("motor_vehicle"), !exempt.contains("vehicle") else {
            return nil
        }
        func ways(_ role: String) -> Set<OSMNodeID> {
            Set(members.filter { $0.type == "way" && $0.role == role }.map(\.ref))
        }
        self.kind = kind
        from = ways("from")
        to = ways("to")
        viaWays = ways("via")
        viaNode = members.first { $0.type == "node" && $0.role == "via" }?.ref
        guard !from.isEmpty, !to.isEmpty, viaNode != nil || !viaWays.isEmpty else { return nil }
    }

    private static func kind(from tags: [String: String]) -> String? {
        for base in ["restriction:motorcar", "restriction:motor_vehicle", "restriction"] {
            for key in [base, base + ":conditional"] {
                guard let value = tags[key]?.lowercased() else { continue }
                let kind = value.prefix { $0 != "@" }.trimmingCharacters(in: .whitespaces)
                if kind.hasPrefix("no_") || kind.hasPrefix("only_") { return kind }
            }
        }
        return nil
    }

    static func bannedSequences(_ rules: [TurnRule], in graph: RoadGraph) -> [[EdgeIndex]] {
        guard !rules.isEmpty else { return [] }
        let approachWays = rules.reduce(into: Set<OSMNodeID>()) { $0.formUnion($1.from) }
        var approaches: [OSMNodeID: [EdgeIndex]] = [:]
        for (index, edge) in graph.edges.enumerated() where approachWays.contains(edge.osmWayID) {
            approaches[edge.osmWayID, default: []].append(EdgeIndex(index))
        }
        var sequences = Set<[EdgeIndex]>()
        for rule in rules {
            let incoming = rule.from.flatMap { approaches[$0] ?? [] }
            let paths = rule.viaNode.map { rule.nodePaths(incoming, viaNode: $0, in: graph) }
                ?? rule.wayPaths(incoming, in: graph)
            sequences.formUnion(rule.banned(paths, in: graph))
        }
        return sequences.sorted { $0.lexicographicallyPrecedes($1) }
    }

    private typealias Path = (approach: [EdgeIndex], exits: [EdgeIndex])

    private func banned(_ paths: [Path], in graph: RoadGraph) -> [[EdgeIndex]] {
        paths.flatMap { path -> [[EdgeIndex]] in
            guard let last = path.approach.last, !path.exits.isEmpty else { return [] }
            let forbidden = isMandatory
                ? graph.outEdgeRange(of: graph.edges[Int(last)].to).filter { !path.exits.contains($0) }
                : path.exits
            return forbidden.map { path.approach + [$0] }
        }
    }

    private func nodePaths(_ incoming: [EdgeIndex], viaNode: OSMNodeID, in graph: RoadGraph) -> [Path] {
        guard let node = graph.osmToIndex[viaNode] else { return [] }
        let approaches = incoming.filter { graph.edges[Int($0)].to == node }
        return approaches.map { approach in
            let candidates = exits(after: approach, in: graph)
            let ambiguous = approaches.count > 1 || candidates.count > 1
            let matching = ambiguous && !isUTurn
                ? candidates.filter { matchesAngle(from: approach, to: $0, in: graph) }
                : candidates
            return (approach: [approach], exits: matching)
        }
    }

    private func wayPaths(_ incoming: [EdgeIndex], in graph: RoadGraph) -> [Path] {
        let maxEdges = 12
        return incoming.compactMap { approach -> Path? in
            var frontier: [[EdgeIndex]] = [[approach]]
            var visited: Set<NodeIndex> = [graph.edges[Int(approach)].from, graph.edges[Int(approach)].to]
            for _ in 0..<maxEdges {
                var following: [[EdgeIndex]] = []
                for path in frontier {
                    let node = graph.edges[Int(path[path.count - 1])].to
                    for out in graph.outEdgeRange(of: node) {
                        let edge = graph.edges[Int(out)]
                        guard viaWays.contains(edge.osmWayID), visited.insert(edge.to).inserted else { continue }
                        following.append(path + [out])
                    }
                }
                for path in following {
                    let matching = exits(after: path[path.count - 1], in: graph)
                    if !matching.isEmpty { return (approach: path, exits: matching) }
                }
                if following.isEmpty { return nil }
                frontier = following
            }
            return nil
        }
    }

    private func exits(after edgeIndex: EdgeIndex, in graph: RoadGraph) -> [EdgeIndex] {
        let edge = graph.edges[Int(edgeIndex)]
        return graph.outEdgeRange(of: edge.to).filter { candidate in
            let out = graph.edges[Int(candidate)]
            guard to.contains(out.osmWayID) else { return false }
            guard out.osmWayID == edge.osmWayID else { return true }
            return (out.to == edge.from) == isUTurn
        }
    }

    private func matchesAngle(from approach: EdgeIndex, to exit: EdgeIndex, in graph: RoadGraph) -> Bool {
        let angle = DefaultCostModel.signedTurnAngle(
            from: graph.edges[Int(approach)], to: graph.edges[Int(exit)], in: graph
        )
        if kind.hasSuffix("left_turn") { return angle < -12 }
        if kind.hasSuffix("right_turn") { return angle > 12 }
        if kind.hasSuffix("straight_on") { return abs(angle) < 45 }
        return true
    }
}
