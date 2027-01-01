import Foundation
import CoreLocation

enum RoadGraphSerializer {

    static let formatVersion: UInt8 = 5
    /// Files of this version do not say which ramps belong to a highway, so all of them count.
    static let versionWithoutRamps: UInt8 = 4

    private static let magic: [UInt8] = [0x53, 0x52, 0x47, 0x31]

    private static let coordFactor = 1_000_000.0

    private static let latRange = -90.0...90.0
    private static let lonRange = -180.0...180.0

    private static func encodeLat(_ lat: Double) -> Int32 {
        let clamped = min(max(lat.isFinite ? lat : 0, latRange.lowerBound), latRange.upperBound)
        return Int32((clamped * coordFactor).rounded())
    }

    private static func encodeLon(_ lon: Double) -> Int32 {
        let clamped = min(max(lon.isFinite ? lon : 0, lonRange.lowerBound), lonRange.upperBound)
        return Int32((clamped * coordFactor).rounded())
    }

    static func serialize(_ graph: RoadGraph) -> Data {
        var writer = ByteWriter()
        writer.writeBytes(magic)
        writer.writeU8(formatVersion)

        writer.writeU32(UInt32(graph.geometry.count))
        var prevLat: Int32 = 0
        var prevLon: Int32 = 0
        for coord in graph.geometry {
            let lat = encodeLat(coord.latitude)
            let lon = encodeLon(coord.longitude)
            writer.writeVarintSigned(Int64(lat) - Int64(prevLat))
            writer.writeVarintSigned(Int64(lon) - Int64(prevLon))
            prevLat = lat
            prevLon = lon
        }

        writer.writeU32(UInt32(graph.nodes.count))
        for node in graph.nodes {
            writer.writeI64(node.osmID)
            writer.writeI32(encodeLat(node.coordinate.latitude))
            writer.writeI32(encodeLon(node.coordinate.longitude))
            writer.writeI32(node.firstEdge)
            writer.writeI32(node.edgeCount)
            var flags: UInt8 = 0
            if node.isIntersection { flags |= 1 << 0 }
            if node.hasTrafficSignal { flags |= 1 << 1 }
            if node.hasStopSign { flags |= 1 << 2 }
            flags |= node.barrier.rawValue << 3
            writer.writeU8(flags)
        }

        writer.writeU32(UInt32(graph.edges.count))
        for edge in graph.edges {
            writer.writeI32(edge.from)
            writer.writeI32(edge.to)
            writer.writeI32(edge.geometryRange.lowerBound)
            writer.writeI32(edge.geometryRange.upperBound)
            writer.writeF64(edge.lengthMeters)
            writer.writeF32(edge.freeFlowSpeedMPS)
            writer.writeI64(edge.osmWayID)
            writer.writeU8(edge.roadClass.rawValue)
            writer.writeU16(edge.attrs.rawValue)
            writer.writeU8(edge.oncomingLanes)
        }

        writer.writeU32(UInt32(graph.labels.count))
        for label in graph.labels {
            for text in [label.name, label.ref, label.destination, label.destinationRef, label.exitNumber] {
                writer.writeText(text)
            }
        }
        for edge in graph.edges {
            writer.writeI32(edge.label)
            writer.writeU8(edge.lanes)
            writer.writeU8(edge.controls.rawValue)
        }

        writer.writeU32(UInt32(graph.restrictions.sequences.count))
        for sequence in graph.restrictions.sequences {
            writer.writeU16(UInt16(clamping: sequence.count))
            for edge in sequence.prefix(Int(UInt16.max)) { writer.writeI32(edge) }
        }

        writer.writeF32(graph.graphMaxSpeedMPS)

        return writer.data
    }

    static func deserialize(_ data: Data) -> RoadGraph? {
        var reader = ByteReader(data)
        guard let head = reader.readBytes(4), head == magic else { return nil }
        guard let version = reader.readU8(), version == formatVersion || version == versionWithoutRamps else { return nil }

        guard let geomCount = reader.readU32() else { return nil }
        guard reader.canHold(count: geomCount, minBytesEach: 2) else { return nil }
        var geometry: [CLLocationCoordinate2D] = []
        geometry.reserveCapacity(Int(geomCount))
        var prevLat: Int32 = 0
        var prevLon: Int32 = 0
        for _ in 0..<geomCount {
            guard let dLat = reader.readVarintSigned(), let dLon = reader.readVarintSigned() else { return nil }
            prevLat = Int32(truncatingIfNeeded: Int64(prevLat) &+ dLat)
            prevLon = Int32(truncatingIfNeeded: Int64(prevLon) &+ dLon)
            let lat = Double(prevLat) / coordFactor
            let lon = Double(prevLon) / coordFactor
            guard latRange.contains(lat), lonRange.contains(lon) else { return nil }
            geometry.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }

        guard let nodeCount = reader.readU32() else { return nil }
        guard reader.canHold(count: nodeCount, minBytesEach: 25) else { return nil }
        var nodes: [GraphNode] = []
        nodes.reserveCapacity(Int(nodeCount))
        var osmToIndex: [OSMNodeID: NodeIndex] = [:]
        osmToIndex.reserveCapacity(Int(nodeCount))
        for index in 0..<nodeCount {
            guard let osmID = reader.readI64(),
                  let lat = reader.readI32(),
                  let lon = reader.readI32(),
                  let firstEdge = reader.readI32(),
                  let edgeCount = reader.readI32(),
                  let flags = reader.readU8(),
                  let barrier = NodeBarrier(rawValue: flags >> 3) else { return nil }
            let nodeLat = Double(lat) / coordFactor
            let nodeLon = Double(lon) / coordFactor
            guard latRange.contains(nodeLat), lonRange.contains(nodeLon) else { return nil }
            osmToIndex[osmID] = NodeIndex(index)
            nodes.append(GraphNode(
                osmID: osmID,
                coordinate: CLLocationCoordinate2D(
                    latitude: nodeLat,
                    longitude: nodeLon
                ),
                firstEdge: firstEdge,
                edgeCount: edgeCount,
                isIntersection: flags & (1 << 0) != 0,
                hasTrafficSignal: flags & (1 << 1) != 0,
                hasStopSign: flags & (1 << 2) != 0,
                barrier: barrier
            ))
        }

        guard let edgeCount = reader.readU32() else { return nil }
        guard reader.canHold(count: edgeCount, minBytesEach: 40) else { return nil }
        var edges: [GraphEdge] = []
        edges.reserveCapacity(Int(edgeCount))
        for _ in 0..<edgeCount {
            guard let from = reader.readI32(),
                  let to = reader.readI32(),
                  let lower = reader.readI32(),
                  let upper = reader.readI32(),
                  let length = reader.readF64(),
                  let speed = reader.readF32(),
                  let wayID = reader.readI64(),
                  let classRaw = reader.readU8(),
                  let attrsRaw = reader.readU16(),
                  let oncoming = reader.readU8(),
                  lower <= upper else { return nil }
            edges.append(GraphEdge(
                from: from,
                to: to,
                geometryRange: lower..<upper,
                lengthMeters: length,
                freeFlowSpeedMPS: speed,
                osmWayID: wayID,
                roadClass: RoadClass(rawValue: classRaw) ?? .unknown,
                attrs: version == versionWithoutRamps && EdgeAttributes(rawValue: attrsRaw).contains(.link)
                    ? EdgeAttributes(rawValue: attrsRaw).union(.highwayRamp) : EdgeAttributes(rawValue: attrsRaw),
                oncomingLanes: oncoming
            ))
        }

        guard let labelCount = reader.readU32(), reader.canHold(count: labelCount, minBytesEach: 10) else { return nil }
        var labels: [EdgeLabel] = []
        labels.reserveCapacity(Int(labelCount))
        for _ in 0..<labelCount {
            var fields: [String?] = []
            for _ in 0..<5 {
                guard let field = reader.readText() else { return nil }
                fields.append(field.value)
            }
            labels.append(EdgeLabel(
                name: fields[0], ref: fields[1], destination: fields[2],
                destinationRef: fields[3], exitNumber: fields[4]
            ))
        }
        for index in edges.indices {
            guard let label = reader.readI32(), label >= -1, Int(label) < labels.count,
                  let lanes = reader.readU8(), let controls = reader.readU8() else { return nil }
            edges[index].label = label
            edges[index].lanes = lanes
            edges[index].controls = EdgeControls(rawValue: controls)
        }

        guard let sequenceCount = reader.readU32(),
              reader.canHold(count: sequenceCount, minBytesEach: 10) else { return nil }
        var sequences: [[EdgeIndex]] = []
        sequences.reserveCapacity(Int(sequenceCount))
        for _ in 0..<sequenceCount {
            guard let length = reader.readU16(), length >= 2,
                  reader.canHold(count: UInt32(length), minBytesEach: 4) else { return nil }
            var sequence: [EdgeIndex] = []
            for _ in 0..<length {
                guard let edge = reader.readI32(), edge >= 0, Int(edge) < edges.count else { return nil }
                sequence.append(edge)
            }
            sequences.append(sequence)
        }

        guard let maxSpeed = reader.readF32() else { return nil }

        let totalNodes = nodes.count
        let totalEdges = edges.count
        let totalGeometry = geometry.count
        for node in nodes {
            let first = Int(node.firstEdge)
            let count = Int(node.edgeCount)
            guard count >= 0, first >= 0, first <= totalEdges, first + count <= totalEdges else { return nil }
        }

        var runningOffset = 0
        for (nodeIndex, node) in nodes.enumerated() {
            let count = Int(node.edgeCount)
            guard count > 0 else { continue }
            guard Int(node.firstEdge) == runningOffset else { return nil }
            let nodeID = NodeIndex(nodeIndex)
            for e in runningOffset ..< (runningOffset + count) {
                guard edges[e].from == nodeID else { return nil }
            }
            runningOffset += count
        }
        guard runningOffset == totalEdges else { return nil }
        var derivedMax: Float = 0
        for edge in edges {
            guard Int(edge.from) >= 0, Int(edge.from) < totalNodes,
                  Int(edge.to) >= 0, Int(edge.to) < totalNodes else { return nil }
            let lower = Int(edge.geometryRange.lowerBound)
            let upper = Int(edge.geometryRange.upperBound)
            guard lower >= 0, upper >= lower, upper <= totalGeometry,
                  upper - lower >= 2 else { return nil }
            guard edge.freeFlowSpeedMPS.isFinite, edge.freeFlowSpeedMPS >= 0,
                  edge.lengthMeters.isFinite, edge.lengthMeters >= 0 else { return nil }
            if edge.freeFlowSpeedMPS > derivedMax {
                derivedMax = edge.freeFlowSpeedMPS
            }
        }

        let validatedMax = (maxSpeed.isFinite && maxSpeed >= derivedMax) ? maxSpeed : derivedMax

        let snapIndex = RoadGraphBuilder.buildSnapIndex(edges: edges, geometry: geometry)
        return RoadGraph(
            nodes: nodes,
            edges: edges,
            geometry: geometry,
            osmToIndex: osmToIndex,
            snapIndex: snapIndex,
            graphMaxSpeedMPS: validatedMax,
            labels: labels,
            restrictions: TurnRestrictions(sequences: sequences)
        )
    }
}

private struct ByteWriter {
    private(set) var data = Data()

    mutating func writeBytes(_ bytes: [UInt8]) { data.append(contentsOf: bytes) }
    mutating func writeU8(_ v: UInt8) { data.append(v) }

    mutating func writeU16(_ v: UInt16) {
        data.append(UInt8(v & 0xff))
        data.append(UInt8((v >> 8) & 0xff))
    }

    mutating func writeU32(_ v: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8((v >> shift) & 0xff)) }
    }

    mutating func writeI32(_ v: Int32) { writeU32(UInt32(bitPattern: v)) }

    mutating func writeI64(_ v: Int64) {
        let u = UInt64(bitPattern: v)
        for shift in stride(from: 0, to: 64, by: 8) { data.append(UInt8((u >> shift) & 0xff)) }
    }

    mutating func writeText(_ text: String?) {
        guard let text, text.utf8.count < Int(UInt16.max) else { return writeU16(.max) }
        writeU16(UInt16(text.utf8.count))
        data.append(contentsOf: text.utf8)
    }

    mutating func writeF32(_ v: Float) { writeU32(v.bitPattern) }

    mutating func writeF64(_ v: Double) {
        let u = v.bitPattern
        for shift in stride(from: 0, to: 64, by: 8) { data.append(UInt8((u >> shift) & 0xff)) }
    }

    mutating func writeVarintSigned(_ v: Int64) {
        var zig = UInt64(bitPattern: (v << 1) ^ (v >> 63))
        while zig >= 0x80 {
            data.append(UInt8((zig & 0x7f) | 0x80))
            zig >>= 7
        }
        data.append(UInt8(zig))
    }
}

private struct TextField {
    let value: String?
}

private struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    private mutating func next() -> UInt8? {
        guard offset < data.endIndex else { return nil }
        defer { offset += 1 }
        return data[offset]
    }

    private var remaining: Int { data.endIndex - offset }

    func canHold(count: UInt32, minBytesEach: Int) -> Bool {
        UInt64(count) * UInt64(minBytesEach) <= UInt64(remaining)
    }

    mutating func readBytes(_ count: Int) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            guard let b = next() else { return nil }
            out.append(b)
        }
        return out
    }

    mutating func readU8() -> UInt8? { next() }

    mutating func readU16() -> UInt16? {
        guard let b0 = next(), let b1 = next() else { return nil }
        return UInt16(b0) | (UInt16(b1) << 8)
    }

    mutating func readU32() -> UInt32? {
        var v: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            guard let b = next() else { return nil }
            v |= UInt32(b) << shift
        }
        return v
    }

    mutating func readI32() -> Int32? { readU32().map { Int32(bitPattern: $0) } }

    mutating func readI64() -> Int64? {
        var v: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 8) {
            guard let b = next() else { return nil }
            v |= UInt64(b) << shift
        }
        return Int64(bitPattern: v)
    }

    mutating func readText() -> TextField? {
        guard let count = readU16() else { return nil }
        if count == .max { return TextField(value: nil) }
        guard let bytes = readBytes(Int(count)), let text = String(bytes: bytes, encoding: .utf8) else { return nil }
        return TextField(value: text)
    }

    mutating func readF32() -> Float? { readU32().map { Float(bitPattern: $0) } }

    mutating func readF64() -> Double? {
        var u: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 8) {
            guard let b = next() else { return nil }
            u |= UInt64(b) << shift
        }
        return Double(bitPattern: u)
    }

    mutating func readVarintSigned() -> Int64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard let b = next() else { return nil }
            result |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { break }
            shift += 7
            if shift >= 64 { return nil }
        }
        return Int64(bitPattern: (result >> 1) ^ (~(result & 1) &+ 1))
    }
}
