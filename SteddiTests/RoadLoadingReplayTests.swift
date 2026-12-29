import Testing
import Foundation
import CoreLocation
@testable import Steddi

private func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []

    var queries: [String] { lock.withLock { bodies } }

    func record(_ request: URLRequest) {
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8)?.removingPercentEncoding ?? ""
        lock.withLock { bodies.append(body) }
    }
}

private func reply(_ text: String, to request: URLRequest) -> (Data, URLResponse) {
    let response = HTTPURLResponse(
        url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil
    )
    return (Data(text.utf8), response ?? URLResponse())
}

/// One street along the equator, about 2.2 km.
private let street = #"{"elements":["#
    + #"{"type":"node","id":1,"lat":0,"lon":0},{"type":"node","id":2,"lat":0,"lon":0.02},"#
    + #"{"type":"way","id":10,"nodes":[1,2],"tags":{"highway":"residential"}}]}"#

private func roadLoadingDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("RoadLoading-\(UUID().uuidString)", isDirectory: true)
}

private func boxes(in query: String) -> [[Double]] {
    let pattern = #/\((-?\d+\.\d+),(-?\d+\.\d+),(-?\d+\.\d+),(-?\d+\.\d+)\)/#
    return query.matches(of: pattern).compactMap { match in
        let sides = [match.1, match.2, match.3, match.4].compactMap { Double($0) }
        return sides.count == 4 ? sides : nil
    }
}

private func covers(_ query: String, _ point: CLLocationCoordinate2D) -> Bool {
    boxes(in: query).contains {
        $0[0] <= point.latitude && point.latitude <= $0[2] && $0[1] <= point.longitude && point.longitude <= $0[3]
    }
}

@Suite("Road loading", .serialized)
@MainActor
struct RoadLoadingReplayTests {

    @Test("A freeway bowing 5 km off a 70-mile chord is inside the query")
    func bowedFreeway() throws {
        let stops = [at(40, -100), at(40, -98.68)]
        let tiles = try #require(RoadTiles.covering(stops: stops, seeds: []))
        let query = RoadTiles.overpassQuery(for: tiles.needed)
        for step in 0...20 {
            let t = Double(step) / 20
            #expect(covers(query, at(40 + 0.045 * sin(t * .pi), -100 + 1.32 * t)))
        }
        #expect(tiles.fetched.isSuperset(of: tiles.needed))
        #expect(tiles.fetched.count < 1_500)
    }

    @Test("The router loads roads along the routes it is given, however far they stray")
    func seedsWidenTheQuery() async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let source = RoadGraphSource(
            transport: { recorder.record($0); return reply(street, to: $0) }, cacheDirectory: directory
        )
        let router = CustomRouter(graphSource: source, routeSeeds: { _ in [[at(40, -100), at(40.5, -99.5), at(40, -99)]] })
        _ = await router.generateRoute(RouteRequest(
            origin: at(40, -100), destination: at(40, -99),
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        ))
        #expect(recorder.queries.contains { covers($0, at(40.5, -99.5)) })
    }

    @Test("A trip too long to hold in memory is refused")
    func tooLong() {
        #expect(RoadTiles.covering(stops: [at(40, -100), at(40, -95)], seeds: []) == nil)
    }

    @Test("Adding a second plot point downloads nothing new")
    func secondPlotPoint() async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let source = RoadGraphSource(
            transport: { recorder.record($0); return reply(street, to: $0) }, cacheDirectory: directory
        )
        #expect(await source.load(stops: [at(0, 0.001), at(0, 0.008), at(0, 0.019)]) != nil)
        #expect(await source.load(stops: [at(0, 0.001), at(0, 0.008), at(0, 0.012), at(0, 0.019)]) != nil)
        #expect(recorder.queries.count == 1)

        let relaunched = RoadGraphSource(
            transport: { recorder.record($0); return reply(street, to: $0) }, cacheDirectory: directory
        )
        #expect(await relaunched.load(stops: [at(0, 0.002), at(0, 0.015)]) != nil)
        #expect(recorder.queries.count == 1)
    }

    @Test("A plot point beyond the loaded area downloads only the missing part")
    func incrementalDownload() async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let source = RoadGraphSource(
            transport: { recorder.record($0); return reply(street, to: $0) }, cacheDirectory: directory
        )
        _ = await source.load(stops: [at(0, 0.001), at(0, 0.019)])
        _ = await source.load(stops: [at(0, 0.001), at(0.3, 0.01), at(0, 0.019)])
        #expect(recorder.queries.count >= 2)
        #expect(!covers(recorder.queries[1], at(0.001, 0.001)))
    }

    @Test("An abandoned or empty download is retried on the next server and never saved", arguments: [
        #"{"elements":[]}"#,
        #"{"remark":"runtime error: Query timed out in \"query\" at line 1 after 26 seconds.","elements":[{"type":"node","id":1,"lat":0,"lon":0},{"type":"node","id":2,"lat":0,"lon":0.02},{"type":"way","id":10,"nodes":[1,2],"tags":{"highway":"residential"}}]}"#
    ])
    func badDownload(body: String) async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let stops = [at(0, 0.001), at(0, 0.019)]
        let failing = RoadGraphSource(
            transport: { recorder.record($0); return reply(body, to: $0) }, cacheDirectory: directory
        )
        #expect(await failing.load(stops: stops) == nil)
        #expect(recorder.queries.count == RoadGraphSource.endpoints.count)

        let working = RoadGraphSource(
            transport: { recorder.record($0); return reply(street, to: $0) }, cacheDirectory: directory
        )
        #expect(await working.load(stops: stops) != nil)
        #expect(recorder.queries.count == RoadGraphSource.endpoints.count + 1)
    }

    @Test("Road data that misses one end of the trip is not kept")
    func missingEnd() async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let source = RoadGraphSource(
            transport: { recorder.record($0); return reply(street, to: $0) }, cacheDirectory: directory
        )
        #expect(await source.load(stops: [at(0, 0.001), at(0.02, 0.019)]) == nil)
        #expect(await source.load(stops: [at(0, 0.001), at(0.02, 0.019)]) == nil)
        #expect(recorder.queries.count == 2)
    }

    @Test("A server that refuses the app is skipped for the next one")
    func refusalRotates() async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = RoadGraphSource(transport: { request in
            guard request.url?.host == "overpass.private.coffee", let url = request.url,
                  let refusal = HTTPURLResponse(url: url, statusCode: 406, httpVersion: nil, headerFields: nil) else {
                return reply(street, to: request)
            }
            return (Data(), refusal)
        }, cacheDirectory: directory)
        #expect(await source.load(stops: [at(0, 0.001), at(0, 0.019)]) != nil)
    }

    @Test("Past the time limit the caller moves on, and the finished download serves the next try")
    func timeLimit() async {
        let directory = roadLoadingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let (gate, opener) = AsyncStream<Void>.makeStream()
        let source = RoadGraphSource(transport: { request in
            recorder.record(request)
            for await _ in gate { break }
            return reply(street, to: request)
        }, cacheDirectory: directory)
        let request = RouteRequest(
            origin: at(0, 0.001), destination: at(0, 0.019),
            preferences: RoutePreferences(avoidsTolls: false, avoidsHighways: false)
        )
        let hurried = CustomRouter(graphSource: source, timeLimitSeconds: 0.05)
        #expect(await hurried.generateRoute(request) == nil)

        opener.yield()
        for _ in 0..<500 where source.graph == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(source.graph != nil)
        #expect(await CustomRouter(graphSource: source).generateRoute(request) != nil)
        #expect(recorder.queries.count == 1)
    }

    @Test("Overlapping downloads join without repeating a road")
    func combining() {
        let part = OverpassGraphResponse(elements: [
            .init(type: "node", id: 1, tags: nil, nodes: nil, lat: 0, lon: 0),
            .init(type: "way", id: 1, tags: nil, nodes: [1], lat: nil, lon: nil)
        ])
        #expect(OverpassGraphResponse(combining: [part, part]).elements.count == 2)
    }
}
