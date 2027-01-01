import Foundation
import CoreLocation

struct OverpassGraphResponse: Decodable, Sendable {
    let elements: [Element]
    var remark: String? = nil

    struct Element: Decodable, Sendable {
        let type: String                  // "way" | "node" | "relation"
        let id: Int64
        let tags: [String: String]?
        let nodes: [Int64]?               // ordered node-id sequence
        let lat: Double?
        let lon: Double?
        var members: [Member]? = nil
    }

    struct Member: Decodable, Sendable {
        let type: String
        let ref: Int64
        let role: String?
    }
}

enum RoadGraphBuilder {

    private struct NodeAccumulator {
        let coordinate: CLLocationCoordinate2D
        var wayRefCount: Int = 0
        var hasTrafficSignal: Bool = false
        var hasStopSign: Bool = false
        var nodeIndex: NodeIndex?
        var controlDirection: ControlDirection = .unspecified
        var barrier: NodeBarrier = .open
        var exitNumber: String?
    }

    /// Which way of travel a mapped signal or stop sign faces, relative to its road's drawing order.
    private enum ControlDirection {
        case forward, backward, both, unspecified

        init(tags: [String: String]) {
            switch (tags["traffic_signals:direction"] ?? tags["direction"])?.lowercased() {
            case "forward": self = .forward
            case "backward": self = .backward
            case "both": self = .both
            default: self = .unspecified
            }
        }
    }

    private static let junctionReachMeters: Double = 40

    static func buildGraph(from response: OverpassGraphResponse) -> RoadGraph {
        var nodeAcc: [OSMNodeID: NodeAccumulator] = [:]
        var ways: [(id: OSMNodeID, nodeIDs: [OSMNodeID], tags: [String: String])] = []
        var turnRules: [TurnRule] = []

        for element in response.elements {
            switch element.type {
            case "node":
                guard let lat = element.lat, let lon = element.lon else { continue }
                guard GraphSpatialIndex.isIndexable(
                    CLLocationCoordinate2D(latitude: lat, longitude: lon)
                ) else { continue }
                let tags = element.tags ?? [:]
                let highway = tags["highway"]?.lowercased()
                nodeAcc[element.id] = NodeAccumulator(
                    coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                    hasTrafficSignal: highway == "traffic_signals" || tags["traffic_signals"] != nil,
                    hasStopSign: highway == "stop" || highway == "give_way",
                    controlDirection: ControlDirection(tags: tags),
                    barrier: OSMTagParsing.parseBarrier(tags: tags),
                    exitNumber: highway == "motorway_junction" ? tags["ref"] : nil
                )
            case "way":
                guard let nodeIDs = element.nodes, nodeIDs.count >= 2 else { continue }
                let tags = element.tags ?? [:]
                guard OSMTagParsing.parseRoadClass(tags["highway"]) != .unknown,
                      OSMTagParsing.isOpenToAllDrivers(tags: tags) else { continue }
                ways.append((id: element.id, nodeIDs: nodeIDs, tags: tags))
            case "relation":
                if let rule = TurnRule(element) { turnRules.append(rule) }
            default:
                continue
            }
        }

        var validWays: [(id: OSMNodeID, nodeIDs: [OSMNodeID], tags: [String: String])] = []
        validWays.reserveCapacity(ways.count)
        for way in ways {
            let present = way.nodeIDs.filter { nodeAcc[$0] != nil }
            guard present.count >= 2 else { continue }
            validWays.append((id: way.id, nodeIDs: present, tags: way.tags))
            for nodeID in Set(present) {
                nodeAcc[nodeID]?.wayRefCount += 1
            }
        }

        var nodes: [GraphNode] = []
        var osmToIndex: [OSMNodeID: NodeIndex] = [:]

        var promoted = Set<OSMNodeID>()
        for way in validWays {
            guard let firstNode = way.nodeIDs.first, let lastNode = way.nodeIDs.last else { continue }
            promoted.insert(firstNode)
            promoted.insert(lastNode)
            for nodeID in way.nodeIDs {
                guard let acc = nodeAcc[nodeID], acc.wayRefCount >= 2 || acc.barrier != .open else { continue }
                promoted.insert(nodeID)
            }
        }

        // A ring that meets other roads at one place gets two more nodes, since no edge may end where it began.
        for way in validWays {
            var start = 0
            for end in way.nodeIDs.indices.dropFirst() where promoted.contains(way.nodeIDs[end]) {
                let span = end - start
                if span >= 3, way.nodeIDs[start] == way.nodeIDs[end] {
                    promoted.insert(way.nodeIDs[start + span / 3])
                    promoted.insert(way.nodeIDs[start + span * 2 / 3])
                }
                start = end
            }
        }

        for way in validWays {
            for nodeID in way.nodeIDs where promoted.contains(nodeID) {
                guard nodeAcc[nodeID]?.nodeIndex == nil else { continue }
                let index = NodeIndex(nodes.count)
                nodeAcc[nodeID]?.nodeIndex = index
                osmToIndex[nodeID] = index
                let acc = nodeAcc[nodeID]!
                nodes.append(GraphNode(
                    osmID: nodeID,
                    coordinate: acc.coordinate,
                    firstEdge: 0,        // filled after CSR sort
                    edgeCount: 0,
                    isIntersection: acc.wayRefCount >= 2,
                    hasTrafficSignal: acc.hasTrafficSignal,
                    hasStopSign: acc.hasStopSign,
                    barrier: acc.barrier
                ))
            }
        }

        struct PendingEdge {
            let from: NodeIndex
            let to: NodeIndex
            let coords: [CLLocationCoordinate2D]
            let lengthMeters: Double
            let freeFlowSpeedMPS: Float
            let osmWayID: OSMNodeID
            let roadClass: RoadClass
            let attrs: EdgeAttributes
            let oncomingLanes: UInt8
            let label: EdgeLabel
            let lanes: UInt8
            let controls: EdgeControls
        }
        var pending: [PendingEdge] = []

        for way in validWays {
            let tags = way.tags
            let roadClass = OSMTagParsing.parseRoadClass(tags["highway"])
            let direction = OSMTagParsing.parseOneway(
                oneway: tags["oneway"],
                junction: tags["junction"],
                highway: tags["highway"]
            )
            let speedMPS = Float(OSMTagParsing.freeFlowSpeedMPS(
                maxspeed: tags["maxspeed"],
                highway: (tags["highway"] ?? "").lowercased()
            ) ?? 0)
            let forwardAttrs = edgeAttributes(
                tags: tags, direction: direction, roadClass: roadClass,
                turnLanes: tags["turn:lanes:forward"] ?? tags["turn:lanes"]
            )
            let reverseAttrs = edgeAttributes(
                tags: tags, direction: direction, roadClass: roadClass,
                turnLanes: tags["turn:lanes:backward"] ?? tags["turn:lanes"]
            )
            func oncomingFor(_ traveling: OSMTagParsing.TravelDirection) -> UInt8 {
                UInt8(min(255, OSMTagParsing.oncomingLaneCount(
                    lanes: tags["lanes"],
                    lanesForward: tags["lanes:forward"],
                    lanesBackward: tags["lanes:backward"],
                    oneway: direction,
                    traveling: traveling
                )))
            }
            let oncomingForward = oncomingFor(.forward)
            let oncomingReverse = oncomingFor(.reverse)
            func lanesFor(_ traveling: OSMTagParsing.TravelDirection) -> UInt8 {
                UInt8(min(255, OSMTagParsing.laneCount(
                    lanes: tags["lanes"],
                    lanesForward: tags["lanes:forward"],
                    lanesBackward: tags["lanes:backward"],
                    oneway: direction,
                    traveling: traveling
                )))
            }
            let lanesForward = lanesFor(.forward)
            let lanesReverse = lanesFor(.reverse)
            let labelForward = edgeLabel(tags: tags, direction: direction, traveling: .forward)
            let labelReverse = edgeLabel(tags: tags, direction: direction, traveling: .reverse)

            var segmentCoords: [CLLocationCoordinate2D] = []
            var startNodeID: OSMNodeID?
            var midControls: [(node: NodeAccumulator, vertex: Int)] = []

            for nodeID in way.nodeIDs {
                guard let acc = nodeAcc[nodeID] else { continue }
                segmentCoords.append(acc.coordinate)
                if startNodeID != nil, !promoted.contains(nodeID), acc.hasTrafficSignal || acc.hasStopSign {
                    midControls.append((node: acc, vertex: segmentCoords.count - 1))
                }
                if startNodeID == nil {
                    startNodeID = nodeID
                    continue
                }
                if promoted.contains(nodeID) {
                    if let start = startNodeID,
                       let fromIdx = nodeAcc[start]?.nodeIndex,
                       let toIdx = acc.nodeIndex,
                       segmentCoords.count >= 2,
                       fromIdx != toIdx {
                        let distances = RouteGeometry.cumulativeDistances(segmentCoords)
                        let length = distances.last ?? 0
                        let controls = edgeControls(midControls, distances: distances)
                        if direction.allowsForward {
                            pending.append(PendingEdge(
                                from: fromIdx, to: toIdx, coords: segmentCoords,
                                lengthMeters: length, freeFlowSpeedMPS: speedMPS,
                                osmWayID: way.id, roadClass: roadClass, attrs: forwardAttrs,
                                oncomingLanes: oncomingForward,
                                label: labelForward, lanes: lanesForward, controls: controls.forward
                            ))
                        }
                        if direction.allowsReverse {
                            pending.append(PendingEdge(
                                from: toIdx, to: fromIdx, coords: Array(segmentCoords.reversed()),
                                lengthMeters: length, freeFlowSpeedMPS: speedMPS,
                                osmWayID: way.id, roadClass: roadClass, attrs: reverseAttrs,
                                oncomingLanes: oncomingReverse,
                                label: labelReverse, lanes: lanesReverse, controls: controls.reverse
                            ))
                        }
                    }
                    startNodeID = nodeID
                    segmentCoords = [acc.coordinate]
                    midControls = []
                }
            }
        }

        pending.sort { $0.from < $1.from }

        let isolated = nodesOutsideLargestNetwork(count: nodes.count, links: pending.map { ($0.from, $0.to) })
        var labels: [EdgeLabel] = []
        var labelIndex: [EdgeLabel: Int32] = [:]
        func intern(_ label: EdgeLabel) -> Int32 {
            guard !label.isEmpty else { return -1 }
            if let known = labelIndex[label] { return known }
            let index = Int32(labels.count)
            labels.append(label)
            labelIndex[label] = index
            return index
        }

        var geometryPool: [CLLocationCoordinate2D] = []
        var edges: [GraphEdge] = []
        edges.reserveCapacity(pending.count)
        var firstEdge = [EdgeIndex](repeating: 0, count: nodes.count)
        var edgeCount = [Int32](repeating: 0, count: nodes.count)
        var maxSpeed: Float = 0

        var i = 0
        while i < pending.count {
            let from = pending[i].from
            firstEdge[Int(from)] = EdgeIndex(edges.count)
            var count: Int32 = 0
            while i < pending.count, pending[i].from == from {
                let p = pending[i]
                let lower = Int32(geometryPool.count)
                geometryPool.append(contentsOf: p.coords)
                let upper = Int32(geometryPool.count)
                var label = p.label
                if label.exitNumber == nil, p.roadClass == .link {
                    label.exitNumber = nodeAcc[nodes[Int(from)].osmID]?.exitNumber
                }
                edges.append(GraphEdge(
                    from: p.from,
                    to: p.to,
                    geometryRange: lower..<upper,
                    lengthMeters: p.lengthMeters,
                    freeFlowSpeedMPS: p.freeFlowSpeedMPS,
                    osmWayID: p.osmWayID,
                    roadClass: p.roadClass,
                    attrs: isolated[Int(from)] ? p.attrs.union(.isolated) : p.attrs,
                    oncomingLanes: p.oncomingLanes,
                    label: intern(label),
                    lanes: p.lanes,
                    controls: p.controls
                ))
                maxSpeed = max(maxSpeed, p.freeFlowSpeedMPS)
                count += 1
                i += 1
            }
            edgeCount[Int(from)] = count
        }

        for index in nodes.indices {
            nodes[index] = GraphNode(
                osmID: nodes[index].osmID,
                coordinate: nodes[index].coordinate,
                firstEdge: firstEdge[index],
                edgeCount: edgeCount[index],
                isIntersection: nodes[index].isIntersection,
                hasTrafficSignal: nodes[index].hasTrafficSignal,
                hasStopSign: nodes[index].hasStopSign,
                barrier: nodes[index].barrier
            )
        }

        let snapIndex = buildSnapIndex(edges: edges, geometry: geometryPool)

        var graph = RoadGraph(
            nodes: nodes,
            edges: edges,
            geometry: geometryPool,
            osmToIndex: osmToIndex,
            snapIndex: snapIndex,
            graphMaxSpeedMPS: maxSpeed,
            labels: labels
        )
        graph.restrictions = TurnRestrictions(sequences: TurnRule.bannedSequences(turnRules, in: graph))
        return graph
    }

    private static func edgeControls(
        _ controls: [(node: NodeAccumulator, vertex: Int)],
        distances: [Double]
    ) -> (forward: EdgeControls, reverse: EdgeControls) {
        var forward: EdgeControls = []
        var reverse: EdgeControls = []
        let length = distances.last ?? 0
        for control in controls {
            let fromStart = distances[control.vertex]
            let toEnd = length - fromStart
            if control.node.controlDirection != .backward {
                forward.formUnion(facing(control.node, ahead: toEnd, behind: fromStart))
            }
            if control.node.controlDirection != .forward {
                reverse.formUnion(facing(control.node, ahead: fromStart, behind: toEnd))
            }
        }
        return (forward, reverse)
    }

    /// An untagged control near a junction belongs to the traffic approaching that junction.
    private static func facing(_ node: NodeAccumulator, ahead: Double, behind: Double) -> EdgeControls {
        let nearerEnd = ahead <= behind
        if node.hasTrafficSignal {
            guard node.controlDirection != .unspecified || nearerEnd || behind > junctionReachMeters else { return [] }
            return ahead <= junctionReachMeters ? .signalAtEnd : .signalAlong
        }
        return node.controlDirection != .unspecified || nearerEnd ? .stopAtEnd : []
    }

    private static func edgeLabel(
        tags: [String: String],
        direction: OSMTagParsing.OnewayDirection,
        traveling: OSMTagParsing.TravelDirection
    ) -> EdgeLabel {
        func text(_ key: String) -> String? {
            guard let value = tags[key]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
            return value
        }
        func directional(_ key: String) -> String? {
            text(key + (traveling == .forward ? ":forward" : ":backward")) ?? (direction == .both ? nil : text(key))
        }
        return EdgeLabel(
            name: text("name"),
            ref: text("ref"),
            destination: directional("destination") ?? directional("destination:street")
                ?? (direction == .both ? nil : text("exit_to")),
            destinationRef: directional("destination:ref"),
            exitNumber: directional("junction:ref")
        )
    }

    private static func nodesOutsideLargestNetwork(count: Int, links: [(NodeIndex, NodeIndex)]) -> [Bool] {
        var parent = Array(0..<count)
        var size = [Int](repeating: 1, count: count)
        func root(_ start: Int) -> Int {
            var node = start
            while parent[node] != node {
                parent[node] = parent[parent[node]]
                node = parent[node]
            }
            return node
        }
        for (from, to) in links {
            let a = root(Int(from)), b = root(Int(to))
            guard a != b else { continue }
            let (large, small) = size[a] >= size[b] ? (a, b) : (b, a)
            parent[small] = large
            size[large] += size[small]
        }
        let roots = (0..<count).map(root)
        let largest = roots.map { size[$0] }.max() ?? 0
        return roots.map { size[$0] < largest }
    }

    static func edgeAttributes(
        tags: [String: String],
        direction: OSMTagParsing.OnewayDirection,
        roadClass: RoadClass,
        turnLanes turnLanesTag: String? = nil
    ) -> EdgeAttributes {
        var attrs: EdgeAttributes = []
        if direction != .both { attrs.insert(.oneway) }
        if OSMTagParsing.parseBoolTag(tags["tunnel"], presentIfNonNo: true) { attrs.insert(.tunnel) }
        if OSMTagParsing.parseBoolTag(tags["bridge"], presentIfNonNo: true) { attrs.insert(.bridge) }
        if OSMTagParsing.parseBoolTag(tags["toll"]) { attrs.insert(.toll) }
        let junction = tags["junction"]?.lowercased()
        if junction == "roundabout" || junction == "circular" { attrs.insert(.roundabout) }
        if roadClass == .link { attrs.insert(.link) }
        if OSMTagParsing.isHighwayRamp(tags["highway"]) { attrs.insert(.highwayRamp) }
        if roadClass == .motorway { attrs.insert(.isMotorway) }
        if roadClass == .residential { attrs.insert(.isResidential) }
        if roadClass == .service { attrs.insert(.isService) }

        switch OSMTagParsing.accessLevel(tags: tags) {
        case .restricted: attrs.insert(.privateAccess)
        case .destinationOnly: attrs.insert(.destinationOnly)
        case .allowed: break
        }

        let turnLanes = OSMTagParsing.parseTurnLanes(turnLanesTag ?? tags["turn:lanes"])
        if turnLanes.contains(where: { $0.isDedicatedLeft }) {
            attrs.insert(.dedicatedLeftLane)
        }
        return attrs
    }

    static func buildSnapIndex(
        edges: [GraphEdge],
        geometry: [CLLocationCoordinate2D]
    ) -> GraphSpatialIndex {
        var grid: [GraphSpatialIndex.Cell: [EdgeIndex]] = [:]
        for (edgeIndex, edge) in edges.enumerated() {
            let lower = Int(edge.geometryRange.lowerBound)
            let upper = Int(edge.geometryRange.upperBound)
            guard upper - lower >= 2 else { continue }
            var seen = Set<GraphSpatialIndex.Cell>()
            for i in lower..<(upper - 1) {
                let a = geometry[i]
                let b = geometry[i + 1]
                let latRange = GraphSpatialIndex.cellRange(a.latitude, b.latitude)
                let lonRange = GraphSpatialIndex.cellRange(a.longitude, b.longitude)
                guard latRange.count <= GraphSpatialIndex.maxCellSpanPerSegment,
                      lonRange.count <= GraphSpatialIndex.maxCellSpanPerSegment else { continue }
                for latCell in latRange {
                    for lonCell in lonRange {
                        let cell = GraphSpatialIndex.Cell(lat: latCell, lon: lonCell)
                        if seen.insert(cell).inserted == false { continue }
                        grid[cell, default: []].append(EdgeIndex(edgeIndex))
                    }
                }
            }
        }
        return GraphSpatialIndex(grid: grid)
    }
}
