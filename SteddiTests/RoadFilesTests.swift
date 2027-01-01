import CoreLocation
import Foundation
import Testing
@testable import Steddi

// MARK: - A file host in memory

private struct Writer {
    var data = Data()
    private var strings: [String] = []

    mutating func varint(_ value: UInt64) {
        var value = value
        while value > 0x7F {
            data.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    mutating func count(_ value: Int) { varint(UInt64(value)) }
    mutating func signed(_ value: Int64) { varint(UInt64(bitPattern: value << 1 ^ value >> 63)) }

    mutating func text(_ value: String) {
        if !strings.contains(value) { strings.append(value) }
        count(strings.firstIndex(of: value) ?? 0)
    }

    mutating func tags(_ tags: [String: String]) {
        count(tags.count)
        for (key, value) in tags.sorted(by: { $0.key < $1.key }) {
            text(key)
            text(value)
        }
    }

    var block: Data {
        var head = Writer()
        head.count(RoadFileFormat.version)
        head.count(strings.count)
        for value in strings {
            head.count(value.utf8.count)
            head.data.append(contentsOf: value.utf8)
        }
        return head.data + data
    }

    mutating func fixed<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}

private struct TestNode {
    let id: Int64
    let lat: Double
    let lon: Double
    var tags: [String: String] = [:]
}

private func block(
    nodes: [TestNode],
    ways: [(id: Int64, tags: [String: String], nodes: [Int64])] = [],
    relations: [(id: Int64, tags: [String: String], members: [(kind: UInt8, ref: Int64, role: String)])] = []
) -> Data {
    var writer = Writer()
    writer.count(nodes.count)
    var last = (id: Int64(0), lat: Int64(0), lon: Int64(0))
    for node in nodes {
        let lat = Int64((node.lat * 10_000_000).rounded()), lon = Int64((node.lon * 10_000_000).rounded())
        writer.signed(node.id - last.id)
        writer.signed(lat - last.lat)
        writer.signed(lon - last.lon)
        writer.tags(node.tags)
        last = (node.id, lat, lon)
    }
    writer.count(ways.count)
    var id: Int64 = 0
    var place = 0
    for way in ways {
        writer.signed(way.id - id)
        id = way.id
        writer.tags(way.tags)
        writer.count(way.nodes.count)
        for ref in way.nodes {
            let index = nodes.firstIndex { $0.id == ref } ?? 0
            writer.signed(Int64(index - place))
            place = index
        }
    }
    writer.count(relations.count)
    id = 0
    for relation in relations {
        writer.signed(relation.id - id)
        id = relation.id
        writer.tags(relation.tags)
        writer.count(relation.members.count)
        var ref: Int64 = 0
        for member in relation.members {
            writer.data.append(member.kind)
            writer.signed(member.ref - ref)
            ref = member.ref
            writer.text(member.role)
        }
    }
    return writer.block
}

private let everyCell = [UInt8](repeating: 0xFF, count: 13)

private struct TestBlock {
    let layer: UInt8
    let row: Int
    let column: Int
    var covered = everyCell
    var content: Data?
}

private final class FileHost: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var regions: [String] = []
    private var log: [(file: String, range: String?)] = []
    private var broken = false

    var requests: [(file: String, range: String?)] { lock.withLock { log } }
    func fail(_ isBroken: Bool) { lock.withLock { broken = isBroken } }

    func damage(_ file: String) {
        lock.withLock { files[file] = files[file].map { Data($0.map { $0 ^ 0xFF }) } }
    }

    func add(region name: String, south: Double, west: Double, north: Double, east: Double, blocks: [TestBlock]) throws {
        var pack = Data("SRP1".utf8)
        var index = Writer()
        index.fixed(UInt32(blocks.count))
        for item in blocks {
            let stored = try item.content.map { try ($0 as NSData).compressed(using: .zlib) as Data } ?? Data()
            index.data.append(item.layer)
            index.fixed(Int32(item.row))
            index.fixed(Int32(item.column))
            index.data.append(contentsOf: item.covered)
            index.fixed(UInt64(stored.isEmpty ? 0 : pack.count))
            index.fixed(UInt32(stored.count))
            index.data.append(stored.isEmpty ? Data(count: 16) : RoadBlock.checksum(stored))
            pack.append(stored)
        }
        let indexFile = Data("SRI1".utf8) + (try (index.data as NSData).compressed(using: .zlib) as Data)
        lock.withLock {
            files["\(name).roads"] = pack
            files["\(name).index"] = indexFile
            regions.append("""
                {"south":\(south),"west":\(west),"north":\(north),"east":\(east),"dataDate":"2026-01-01",
                 "pack":{"file":"\(name).roads","bytes":\(pack.count),"sha256":"-"},
                 "index":{"file":"\(name).index","bytes":\(indexFile.count),"sha256":"\(RoadBlock.fullChecksum(indexFile))"}}
                """)
            files["manifest.json"] = Data(#"{"format":1,"regions":[\#(regions.joined(separator: ","))]}"#.utf8)
        }
    }

    var transport: RoadFiles.Transport {
        { request in
            let name = request.url?.lastPathComponent ?? ""
            let range = request.value(forHTTPHeaderField: "Range")
            let (file, broken) = self.lock.withLock { () -> (Data?, Bool) in
                self.log.append((name, range))
                return (self.files[name], self.broken)
            }
            func answer(_ status: Int, _ data: Data) -> (Data, URLResponse) {
                let response = HTTPURLResponse(
                    url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil
                )
                return (data, response ?? URLResponse())
            }
            if broken { throw URLError(.cannotConnectToHost) }
            guard let file else { return answer(404, Data()) }
            guard let range else { return answer(200, file) }
            let ends = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            return answer(206, Data(file[ends[0]...ends[1]]))
        }
    }

    func roadFiles(now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }) throws -> RoadFiles {
        let address = try #require(URL(string: "https://files.example/roads"))
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoadFilesTests-\(UUID().uuidString)", isDirectory: true)
        return RoadFiles(address: address, directory: folder, transport: transport, now: now)
    }
}

// An invented main road through two squares, with a side street, at 39.05 N 98.05 W.
private let mainNodes = [
    TestNode(id: 1, lat: 39.05, lon: -98.05),
    TestNode(id: 2, lat: 39.05, lon: -98.04, tags: ["highway": "traffic_signals"]),
    TestNode(id: 3, lat: 39.05, lon: -97.95),
]
private let mainRoad = (id: Int64(100), tags: ["highway": "primary", "maxspeed": "45 mph"], nodes: [Int64(1), 2, 3])
private let sideStreet = (id: Int64(101), tags: ["highway": "residential", "name": "Elm Street"], nodes: [Int64(2), 4])
private let sideNodes = [mainNodes[1], TestNode(id: 4, lat: 39.06, lon: -98.04)]

private func town() throws -> FileHost {
    let host = FileHost()
    var blocks: [TestBlock] = []
    for column in [-981, -980] {
        blocks.append(TestBlock(layer: 0, row: 390, column: column, content: block(nodes: mainNodes, ways: [mainRoad])))
        blocks.append(TestBlock(layer: 1, row: 390, column: column))
        blocks.append(TestBlock(
            layer: 2, row: 390, column: column,
            content: column == -981 ? block(nodes: sideNodes, ways: [sideStreet]) : nil
        ))
        blocks.append(TestBlock(layer: 3, row: 390, column: column))
    }
    blocks.append(TestBlock(layer: 4, row: 390, column: -981, content: block(
        nodes: [
            TestNode(id: 6, lat: 39.0501, lon: -98.045, tags: ["highway": "speed_camera", "direction": "90"]),
            TestNode(id: 7, lat: 39.0501, lon: -98.03), TestNode(id: 8, lat: 39.05, lon: -98.035),
            TestNode(id: 9, lat: 39.08, lon: -98.045, tags: ["highway": "speed_camera"]),
        ],
        relations: [(
            id: 201, tags: ["type": "enforcement", "enforcement": "traffic_signals"],
            members: [(kind: 0, ref: 7, role: "device"), (kind: 0, ref: 8, role: "from")]
        )]
    )))
    blocks.append(TestBlock(layer: 4, row: 390, column: -980))
    try host.add(region: "town", south: 39.0, west: -98.1, north: 39.1, east: -97.9, blocks: blocks)
    return host
}

private let mainLine = [
    CLLocationCoordinate2D(latitude: 39.05, longitude: -98.05), CLLocationCoordinate2D(latitude: 39.05, longitude: -97.95),
]

// MARK: - Tests

@Suite("Road file format")
struct RoadFileFormatTests {

    @Test("Reads the bytes the builder writes")
    func sample() throws {
        // tools/road-files/test_road_files.py writes the same bytes.
        let hex = "0106" + "07686967687761790b7265736964656e7469616c0474797065" + "0b7265737472696374696f6e0466726f6d03766961"
            + "02" + "14283b00" + "040a0000" + "01" + "0a010001" + "020002" + "01" + "0e010203" + "02010a04000e05"
        let bytes = stride(from: 0, to: hex.count, by: 2).compactMap { offset -> UInt8? in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)
        }
        let elements = try #require(RoadBlock(Data(bytes))).elements
        #expect(elements.map(\.type) == ["node", "node", "way", "relation"])
        #expect(elements.map(\.id) == [10, 12, 5, 7])
        #expect(elements[1].lat == 0.0000025)
        #expect(elements[0].lon == -0.000003)
        #expect(elements[2].tags == ["highway": "residential"])
        #expect(elements[2].nodes == [10, 12])
        #expect(elements[3].tags == ["type": "restriction"])
        #expect(elements[3].members?.map(\.role) == ["from", "via"])
        #expect(elements[3].members?.map(\.ref) == [5, 12])
        #expect(elements[3].members?.map(\.type) == ["way", "node"])
    }

    @Test("A cut or scrambled block is refused, not crashed on")
    func damaged() {
        let good = block(nodes: mainNodes, ways: [mainRoad])
        #expect(RoadBlock(good) != nil)
        for length in 0..<good.count { #expect(RoadBlock(Data(good.prefix(length))) == nil) }
        for index in good.indices {
            var bad = good
            bad[index] = 0xFF
            _ = RoadBlock(bad)
        }
        #expect(RoadFileIndex(Data("SRI1junk".utf8)) == nil)
    }

    @Test("Squares count down west of Greenwich and south of the equator")
    func squares() {
        #expect(RoadCell(row: 3905, column: -9805).square == RoadSquare(row: 390, column: -981))
        #expect(RoadCell(row: -1, column: -10).square == RoadSquare(row: -1, column: -1))
        #expect(RoadCell(row: 3905, column: -9805).place == 55)
    }

    @Test("Only an https address turns the files on")
    func address() {
        #expect(RoadFiles.address(in: Data(#"{"address":""}"#.utf8)) == nil)
        #expect(RoadFiles.address(in: Data(#"{"address":"files.example/roads"}"#.utf8)) == nil)
        #expect(RoadFiles.address(in: Data(#"{"address":"https://files.example/roads"}"#.utf8)) != nil)
    }

    @Test("The app ships with the address of Steddi's road files")
    func shippedAddress() {
        let files = RoadFiles.shared
        #expect(files != nil)
    }
}

@Suite("Road files")
struct RoadFilesTests {

    private let mainTile = RoadTile(tier: 0, row: 390, column: -981)
    private let sideTile = RoadTile(tier: 2, row: 1952, column: -4902)

    @Test("Tiles come back as roads the router can build on")
    func tiles() async throws {
        let files = try town().roadFiles()
        let answer = try #require(await files.roads(for: [mainTile, sideTile]))
        #expect(answer.tiles.isSuperset(of: [mainTile, sideTile]))
        #expect(answer.roads.elements.filter { $0.type == "way" }.map(\.id).sorted() == [100, 101])
        let saved = try JSONDecoder().decode(OverpassGraphResponse.self, from: answer.raw)
        #expect(saved.elements.count == answer.roads.elements.count)
        let graph = RoadGraphBuilder.buildGraph(from: saved)
        #expect(graph.nodes.count == 4)
        #expect(graph.edges.count == 6)
    }

    @Test("A tile without roads is an answer; a tile outside the files is not")
    func emptyAndOutside() async throws {
        let empty = RoadTile(tier: 3, row: 3905, column: -9795)
        let outside = RoadTile(tier: 0, row: 391, column: -981)
        let files = try town().roadFiles()
        let answer = try #require(await files.roads(for: [empty, outside]))
        #expect(answer.tiles.contains(empty))
        #expect(!answer.tiles.contains(outside))
        #expect(await files.roads(for: [outside]) == nil)
    }

    @Test("A tile cut by a border is answered once both areas are read")
    func border() async throws {
        let west = [UInt8](repeating: 0x55, count: 13), east = west.map { ~$0 }
        let half = (id: mainRoad.id, tags: mainRoad.tags, nodes: [Int64(1), 2])
        let host = FileHost()
        try host.add(region: "west", south: 39, west: -98.1, north: 39.1, east: -98, blocks: [
            TestBlock(layer: 0, row: 390, column: -981, covered: west, content: block(nodes: mainNodes, ways: [half])),
        ])
        #expect(try await host.roadFiles().roads(for: [mainTile]) == nil)
        try host.add(region: "east", south: 39, west: -98.1, north: 39.1, east: -98, blocks: [
            TestBlock(layer: 0, row: 390, column: -981, covered: east, content: block(nodes: mainNodes, ways: [mainRoad])),
        ])
        let files = try host.roadFiles()
        let answer = try #require(await files.roads(for: [mainTile]))
        #expect(answer.tiles == [mainTile])
        #expect(answer.roads.elements.first { $0.type == "way" }?.nodes == [1, 2, 3])
    }

    @Test("Blocks beside each other take one request, and none the second time")
    func fewRequests() async throws {
        let host = try town()
        let files = try host.roadFiles()
        _ = await files.roads(for: [mainTile, sideTile])
        #expect(host.requests.map(\.file) == ["manifest.json", "town.index", "town.roads"])
        _ = await files.roads(for: [mainTile, sideTile])
        #expect(host.requests.count == 3)
    }

    @Test("A damaged block is not used")
    func damagedBlock() async throws {
        let host = try town()
        host.damage("town.roads")
        #expect(try await host.roadFiles().roads(for: [mainTile]) == nil)
    }

    @Test("A host that is down is left alone, then tried again")
    func hostDown() async throws {
        let clock = RoadFileClock()
        let host = try town()
        host.fail(true)
        let files = try host.roadFiles(now: { clock.now })
        #expect(await files.roads(for: [mainTile]) == nil)
        #expect(await files.roads(for: [mainTile]) == nil)
        #expect(host.requests.count == 1)
        host.fail(false)
        clock.advance(RoadFiles.restSeconds)
        #expect(await files.roads(for: [mainTile]) != nil)
    }

    @Test("The limits parser reads the roads along a route")
    func limits() async throws {
        let files = try town().roadFiles()
        let data = try #require(await files.limits(along: mainLine, radiusMeters: 35))
        let ways = try OSMSpeedLimitService.parseOverpassResponse(data)
        #expect(ways.map(\.wayID).sorted() == [100, 101])
        #expect(ways.first { $0.wayID == 100 }?.limitMph == 45)
        #expect(ways.first { $0.wayID == 100 }?.geometry.count == 3)
    }

    @Test("Only cameras by the route are given, with where their checks start")
    func cameras() async throws {
        let files = try town().roadFiles()
        let data = try #require(await files.cameras(along: mainLine, radiusMeters: 40))
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.map(\.nodeID) == [6, 7])
        #expect(cameras.map(\.kind) == [.speedCamera, .redLightCamera])
        #expect(cameras[0].facing == 90)
        #expect(cameras[1].travelBearing != nil)
    }

    @Test("Limits in Steddi's own files arrive while another request holds the map servers' line")
    @MainActor
    func limitsDoNotWait() async throws {
        let line = OverpassQueue()
        await line.enter()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoadFilesTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = OSMSpeedLimitService(
            transport: { _ in throw URLError(.notConnectedToInternet) },
            cacheDirectory: folder, queue: line, files: try town().roadFiles()
        )
        let finished = await TimeLimit.value(within: 20) { () -> Bool? in
            await service.prefetch(for: mainLine, routeKey: "main")
            return true
        }
        #expect(finished == true)
        #expect(service.loadedRouteKey == "main")
        #expect(service.speedLimit(at: mainLine[0], heading: 90)?.mph == 45)
    }

    @Test("A route that leaves the files gets no half answer")
    func partlyOutside() async throws {
        let long = mainLine + [CLLocationCoordinate2D(latitude: 39.05, longitude: -97.8)]
        let files = try town().roadFiles()
        #expect(await files.limits(along: long, radiusMeters: 35) == nil)
        #expect(await files.cameras(along: long, radiusMeters: 40) == nil)
    }
}

private final class RoadFileClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}
