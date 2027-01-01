import CoreLocation
import Foundation
import os

private let roadFilesLog = Logger(subsystem: "to.nathancurtis.steddi", category: "RoadFiles")

/// Steddi's own road files, read in small parts from a plain file host. Anything the files don't
/// cover is left to the public map servers.
actor RoadFiles: RoadTileSource {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Nil when the app was built without a file address.
    static let shared: RoadFiles? = {
        guard let file = Bundle.main.url(forResource: "RoadFiles", withExtension: "json"),
              let data = try? Data(contentsOf: file) else { return nil }
        return RoadFiles.address(in: data).map { RoadFiles(address: $0) }
    }()

    static let manifestLife: TimeInterval = 24 * 3600
    static let restSeconds: TimeInterval = 300
    /// The phone has no signal, which says nothing about the host.
    private static let noSignal: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
    ]
    private static let joinGapBytes = 64 * 1024
    private static let maxRequestBytes = 4 * 1024 * 1024
    private static let maxHeldBytes = 16 * 1024 * 1024
    private static let requestsAtOnce = 4
    private static let userAgent = "Steddi/1.0 (steddi.io)"

    private let address: URL
    private let directory: URL
    private let transport: Transport
    private let now: @Sendable () -> Date

    private var manifest: (value: RoadFileManifest, at: Date)?
    private var manifestTask: Task<RoadFileManifest?, Never>?
    private var restingUntil = Date.distantPast
    private var indexes: [String: RoadFileIndex] = [:]
    private var indexTasks: [String: Task<RoadFileIndex?, Never>] = [:]
    private var held: [Part: Data] = [:]
    private var heldOrder: [Part] = []
    private var heldBytes = 0
    private var erases = 0

    init(
        address: URL,
        directory: URL? = nil,
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.address = address
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directory = directory ?? caches.appendingPathComponent("RoadFiles", isDirectory: true)
        self.transport = transport
        self.now = now
    }

    static func address(in data: Data) -> URL? {
        struct Setting: Decodable { let address: String }
        guard let text = (try? JSONDecoder().decode(Setting.self, from: data))?.address,
              let url = URL(string: text), url.scheme?.lowercased() == "https", url.host() != nil else { return nil }
        return url
    }

    // MARK: - Roads by tile

    func roads(for tiles: Set<RoadTile>) async -> RoadTileData? {
        var needs: [UInt8: Set<RoadCell>] = [:]
        for tile in tiles { needs[tile.tier, default: []].formUnion(Self.cells(of: tile)) }
        guard let found = await read(needs) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> RoadTileData? in
            let answered = found.answeredTiles
            guard !answered.isEmpty else { return nil }
            let roads = OverpassGraphResponse(elements: found.elements)
            guard let raw = try? JSONEncoder().encode(RoadDocument(elements: found.elements.map(RoadDocument.Element.init)))
            else { return nil }
            return RoadTileData(tiles: answered, raw: raw, roads: roads)
        }.value
    }

    private static func cells(of tile: RoadTile) -> [RoadCell] {
        guard let side = cellsPerSide(tier: tile.tier) else { return [] }
        return (0..<side).flatMap { row in
            (0..<side).map { RoadCell(row: tile.row * side + row, column: tile.column * side + $0) }
        }
    }

    private static func cellsPerSide(tier: UInt8) -> Int? {
        RoadTier(rawValue: tier).map { RoadFileFormat.cellsPerDegree / Int($0.cellsPerDegree) }
    }

    // MARK: - Roads and cameras along a route

    /// The document a map server gives for the limits query on this line, or nil when the files
    /// don't cover all of it.
    func limits(along line: [CLLocationCoordinate2D], radiusMeters: Double) async -> Data? {
        let tiers: [RoadTier] = [.arterial, .connector, .local]
        guard let found = await readAll(along: line, radiusMeters: radiusMeters, layers: tiers.map(\.rawValue))
        else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.limits(in: found.elements, places: found.places, along: line, radiusMeters: radiusMeters)
        }.value
    }

    static func limits(
        in elements: [OverpassGraphResponse.Element], places: [Int64: CLLocationCoordinate2D],
        along line: [CLLocationCoordinate2D], radiusMeters: Double
    ) -> Data? {
        let corridor = RoadCorridor(line, radiusMeters: radiusMeters)
        let ways = elements.compactMap { element -> RoadDocument.Element? in
            guard element.type == "way", let highway = element.tags?["highway"],
                  highway != "service", highway != "living_street" else { return nil }
            let geometry = (element.nodes ?? []).compactMap { places[$0] }
            guard geometry.count >= 2, corridor.touches(geometry) else { return nil }
            var way = RoadDocument.Element(element)
            way.nodes = nil
            way.geometry = geometry.map { RoadDocument.Point(lat: $0.latitude, lon: $0.longitude) }
            return way
        }
        return try? JSONEncoder().encode(RoadDocument(elements: ways))
    }

    /// The document a map server gives for the camera query on this line, or nil as above.
    func cameras(along line: [CLLocationCoordinate2D], radiusMeters: Double) async -> Data? {
        guard let found = await readAll(
            along: line, radiusMeters: radiusMeters, layers: [RoadFileFormat.cameraLayer]
        ) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            let places = found.places
            let corridor = RoadCorridor(line, radiusMeters: radiusMeters)
            let near = found.elements.compactMap { element -> RoadDocument.Element? in
                if element.type == "node" {
                    guard element.tags != nil, let place = places[element.id], corridor.touches([place]) else { return nil }
                    return RoadDocument.Element(element)
                }
                let members = element.members ?? []
                guard members.contains(where: { member in
                    member.type == "node" && places[member.ref].map { corridor.touches([$0]) } == true
                }) else { return nil }
                var relation = RoadDocument.Element(element)
                relation.members = members.map { member in
                    let place = member.type == "node" ? places[member.ref] : nil
                    return RoadDocument.Member(
                        type: member.type, ref: member.ref, role: member.role ?? "",
                        lat: place?.latitude, lon: place?.longitude
                    )
                }
                return relation
            }
            return try? JSONEncoder().encode(RoadDocument(elements: near))
        }.value
    }

    private func readAll(
        along line: [CLLocationCoordinate2D], radiusMeters: Double, layers: [UInt8]
    ) async -> Found? {
        let cells = RoadCorridor.cells(along: line, radiusMeters: radiusMeters)
        guard !cells.isEmpty,
              let found = await read(Dictionary(uniqueKeysWithValues: layers.map { ($0, cells) })),
              layers.allSatisfy({ layer in cells.allSatisfy { found.covers($0, layer: layer) } }) else { return nil }
        return found
    }

    // MARK: - Reading blocks

    private struct Part: Hashable, Sendable {
        let file: String
        let offset: Int
        let length: Int
    }

    private struct Found: Sendable {
        /// Cells known in full, for each square that was read.
        var covered: [RoadBlockKey: [UInt8]] = [:]
        var blocks: [RoadBlock] = []

        func covers(_ cell: RoadCell, layer: UInt8) -> Bool {
            guard let mask = covered[RoadBlockKey(layer: layer, square: cell.square)] else { return false }
            return mask[cell.place / 8] >> UInt8(cell.place % 8) & 1 == 1
        }

        var answeredTiles: Set<RoadTile> {
            var tiles = Set<RoadTile>()
            for key in covered.keys {
                guard let side = RoadFiles.cellsPerSide(tier: key.layer) else { continue }
                let perSquare = RoadFileFormat.cellsPerSquare / side
                for row in 0..<perSquare {
                    for column in 0..<perSquare {
                        let tile = RoadTile(
                            tier: key.layer, row: key.square.row * perSquare + row,
                            column: key.square.column * perSquare + column
                        )
                        if RoadFiles.cells(of: tile).allSatisfy({ covers($0, layer: key.layer) }) { tiles.insert(tile) }
                    }
                }
            }
            return tiles
        }

        /// Every element once. Neighboring areas each hold the part of a road they could see, so
        /// the longer copy wins.
        var elements: [OverpassGraphResponse.Element] {
            struct Key: Hashable {
                let type: String
                let id: Int64
            }
            var place: [Key: Int] = [:]
            var elements: [OverpassGraphResponse.Element] = []
            for element in blocks.lazy.flatMap(\.elements) {
                let key = Key(type: element.type, id: element.id)
                if let known = place[key] {
                    if (element.nodes?.count ?? 0) > (elements[known].nodes?.count ?? 0) { elements[known] = element }
                } else {
                    place[key] = elements.count
                    elements.append(element)
                }
            }
            return elements
        }

        var places: [Int64: CLLocationCoordinate2D] {
            var places: [Int64: CLLocationCoordinate2D] = [:]
            for element in blocks.lazy.flatMap(\.elements) {
                guard element.type == "node", let lat = element.lat, let lon = element.lon else { continue }
                places[element.id] = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
            return places
        }
    }

    private func read(_ needs: [UInt8: Set<RoadCell>]) async -> Found? {
        var cells: [RoadBlockKey: [RoadCell]] = [:]
        for (layer, needed) in needs {
            for cell in needed { cells[RoadBlockKey(layer: layer, square: cell.square), default: []].append(cell) }
        }
        let squares = Set(cells.keys.map(\.square))
        guard !squares.isEmpty, let manifest = await currentManifest() else { return nil }

        var wanted: [(key: RoadBlockKey, entry: RoadFileIndex.Entry, part: Part)] = []
        for region in manifest.regions where squares.contains(where: region.overlaps) {
            guard let index = await index(of: region) else { continue }
            for (key, needed) in cells {
                guard let entry = index.entries[key], needed.contains(where: entry.covers) else { continue }
                wanted.append((key, entry, Part(file: region.pack.file, offset: entry.offset, length: entry.length)))
            }
        }
        guard !wanted.isEmpty else { return nil }

        let data = await parts(wanted.filter { $0.entry.length > 0 }.map { (part: $0.part, check: $0.entry.check) })
        let jobs = wanted
        return await Task.detached(priority: .userInitiated) { () -> Found? in
            var found = Found()
            for job in jobs {
                if job.entry.length > 0 {
                    guard let block = data[job.part].flatMap({ RoadBlock(compressed: $0) }) else { continue }
                    found.blocks.append(block)
                }
                let known = found.covered[job.key] ?? [UInt8](repeating: 0, count: job.entry.covered.count)
                found.covered[job.key] = zip(known, job.entry.covered).map { $0 | $1 }
            }
            return found.covered.isEmpty ? nil : found
        }.value
    }

    private func parts(_ wanted: [(part: Part, check: Data)]) async -> [Part: Data] {
        var ready: [Part: Data] = [:]
        var missing: [(part: Part, check: Data)] = []
        for item in wanted {
            if let data = held[item.part] { ready[item.part] = data } else { missing.append(item) }
        }
        let requests = Self.joined(missing.map(\.part))
        let downloads = await withTaskGroup(of: (Part, Result<Data, Failure>).self) { group in
            var results: [(Part, Result<Data, Failure>)] = []
            var next = requests.makeIterator()
            for _ in 0..<Self.requestsAtOnce {
                guard let request = next.next() else { break }
                group.addTask { (request, await self.get(request.file, range: request)) }
            }
            for await result in group {
                results.append(result)
                if case .failure = result.1 { continue }
                if let request = next.next() {
                    group.addTask { (request, await self.get(request.file, range: request)) }
                }
            }
            return results
        }
        for (request, result) in downloads {
            guard case .success(let data) = result else { continue }
            for item in missing where item.part.file == request.file && item.part.offset >= request.offset
                && item.part.offset + item.part.length <= request.offset + request.length {
                let start = data.startIndex + item.part.offset - request.offset
                let block = Data(data[start..<(start + item.part.length)])
                guard RoadBlock.checksum(block) == item.check else {
                    roadFilesLog.error("a road block is damaged")
                    continue
                }
                ready[item.part] = block
                hold(block, for: item.part)
            }
        }
        return ready
    }

    /// Neighboring blocks lie close together in the file, so one request can fetch several.
    private static func joined(_ parts: [Part]) -> [Part] {
        var out: [Part] = []
        for part in Set(parts).sorted(by: { ($0.file, $0.offset) < ($1.file, $1.offset) }) {
            if let last = out.last, last.file == part.file {
                let end = max(last.offset + last.length, part.offset + part.length)
                if part.offset - (last.offset + last.length) <= joinGapBytes, end - last.offset <= maxRequestBytes {
                    out[out.count - 1] = Part(file: last.file, offset: last.offset, length: end - last.offset)
                    continue
                }
            }
            out.append(part)
        }
        return out
    }

    private func hold(_ data: Data, for part: Part) {
        guard held.updateValue(data, forKey: part) == nil else { return }
        heldOrder.append(part)
        heldBytes += data.count
        while heldBytes > Self.maxHeldBytes, !heldOrder.isEmpty {
            heldBytes -= held.removeValue(forKey: heldOrder.removeFirst())?.count ?? 0
        }
    }

    /// Drops everything read so far, on disk too, and stops what is on its way.
    func forget() {
        erases += 1
        manifestTask?.cancel()
        indexTasks.values.forEach { $0.cancel() }
        manifest = nil
        indexes = [:]
        held = [:]
        heldOrder = []
        heldBytes = 0
        removeIndexes(except: [])
    }

    // MARK: - Manifest and indexes

    private func currentManifest() async -> RoadFileManifest? {
        if let manifest, now().timeIntervalSince(manifest.at) < Self.manifestLife { return manifest.value }
        if let manifestTask { return await manifestTask.value ?? manifest?.value }
        guard now() >= restingUntil else { return manifest?.value }
        let task = Task { () -> RoadFileManifest? in
            switch await self.get("manifest.json") {
            case .success(let data):
                if let fresh = try? JSONDecoder().decode(RoadFileManifest.self, from: data),
                   fresh.format == RoadFileFormat.version,
                   fresh.regions.allSatisfy({ $0.pack.isPlain && $0.index.isPlain }) { return fresh }
                self.rest()
            case .failure(.refused):
                self.rest()
            case .failure:
                break
            }
            return nil
        }
        manifestTask = task
        let asked = erases
        let answer = await task.value
        manifestTask = nil
        guard asked == erases else { return nil }
        guard let fresh = answer else { return manifest?.value }
        manifest = (fresh, now())
        let current = Set(fresh.regions.map(\.index.file))
        indexes = indexes.filter { current.contains($0.key) }
        removeIndexes(except: current)
        return fresh
    }

    private func index(of region: RoadFileManifest.Region) async -> RoadFileIndex? {
        let file = region.index
        if let index = indexes[file.file] { return index }
        if let task = indexTasks[file.file] { return await task.value }
        let saved = directory.appendingPathComponent(file.file)
        let asked = erases
        let task = Task.detached(priority: .userInitiated) { () -> RoadFileIndex? in
            if let data = try? Data(contentsOf: saved), RoadBlock.fullChecksum(data) == file.sha256,
               let index = RoadFileIndex(data) { return index }
            guard case .success(let data) = await self.get(file.file),
                  RoadBlock.fullChecksum(data) == file.sha256, let index = RoadFileIndex(data) else { return nil }
            await self.save(data, to: saved, asked: asked)
            return index
        }
        indexTasks[file.file] = task
        let index = await task.value
        indexTasks[file.file] = nil
        if asked == erases { indexes[file.file] = index }
        return index
    }

    private func save(_ data: Data, to file: URL, asked: Int) {
        guard asked == erases else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func removeIndexes(except current: Set<String>) {
        let saved = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in saved where file.pathExtension == "index" && !current.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Network

    private enum Failure: Error { case resting, refused, unreachable }

    private func get(_ file: String, range: Part? = nil) async -> Result<Data, Failure> {
        guard now() >= restingUntil else { return .failure(.resting) }
        var request = URLRequest(url: address.appendingPathComponent(file))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = range == nil ? 10 : 20
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let range {
            request.setValue("bytes=\(range.offset)-\(range.offset + range.length - 1)", forHTTPHeaderField: "Range")
        }
        do {
            let (data, response) = try await transport(request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == (range == nil ? 200 : 206), range == nil || data.count == range?.length else {
                // The files this manifest names may have been replaced.
                if status == 404 { manifest?.at = .distantPast } else { rest() }
                roadFilesLog.error("road files answered \(status)")
                return .failure(.refused)
            }
            return .success(data)
        } catch {
            let code = (error as? URLError)?.code
            let isHostDown = code.map { $0 != .cancelled && !Self.noSignal.contains($0) } ?? true
            if !Task.isCancelled, isHostDown { rest() }
            return .failure(.unreachable)
        }
    }

    private func rest() { restingUntil = now().addingTimeInterval(Self.restSeconds) }
}

/// The part of a map server's JSON that the app's parsers read.
private struct RoadDocument: Encodable {
    struct Point: Encodable {
        let lat: Double
        let lon: Double
    }

    struct Member: Encodable {
        let type: String
        let ref: Int64
        let role: String
        var lat: Double?
        var lon: Double?
    }

    struct Element: Encodable {
        let type: String
        let id: Int64
        let tags: [String: String]?
        let lat: Double?
        let lon: Double?
        var nodes: [Int64]?
        var geometry: [Point]?
        var members: [Member]?

        init(_ element: OverpassGraphResponse.Element) {
            type = element.type
            id = element.id
            tags = element.tags
            lat = element.lat
            lon = element.lon
            nodes = element.nodes
            members = element.members?.map { Member(type: $0.type, ref: $0.ref, role: $0.role ?? "") }
        }
    }

    let elements: [Element]
}

private struct RoadCorridor: Sendable {
    private static let stepMeters: Double = 20
    private static let cellStepMeters: Double = 50

    private let near: NearbyPoints
    private let reach: Double

    init(_ line: [CLLocationCoordinate2D], radiusMeters: Double) {
        near = NearbyPoints(line)
        // Both lines are compared at points 20 m apart, which can hide a few meters.
        reach = radiusMeters + 5
    }

    func touches(_ road: [CLLocationCoordinate2D]) -> Bool {
        guard road.count >= 2 else { return road.first.map { near.contains($0, within: reach) } ?? false }
        return zip(road, road.dropFirst()).contains { a, b in
            let pieces = max(1, Int((RouteGeometry.haversineDistance(from: a, to: b) / Self.stepMeters).rounded(.up)))
            return (0...pieces).contains {
                near.contains(RouteGeometry.interpolate(from: a, to: b, t: Double($0) / Double(pieces)), within: reach)
            }
        }
    }

    static func cells(along line: [CLLocationCoordinate2D], radiusMeters: Double) -> Set<RoadCell> {
        let scale = Double(RoadFileFormat.cellsPerDegree)
        var cells = Set<RoadCell>()
        for (a, b) in zip(line, line.dropFirst()) {
            guard GraphSpatialIndex.isIndexable(a), GraphSpatialIndex.isIndexable(b) else { return [] }
            let pieces = max(1, Int((RouteGeometry.haversineDistance(from: a, to: b) / cellStepMeters).rounded(.up)))
            for piece in 0...pieces {
                let point = RouteGeometry.interpolate(from: a, to: b, t: Double(piece) / Double(pieces))
                let lat = radiusMeters / 111_195
                let lon = lat / max(0.1, cos(point.latitude * .pi / 180))
                for row in [point.latitude - lat, point.latitude + lat] {
                    for column in [point.longitude - lon, point.longitude + lon] {
                        cells.insert(RoadCell(
                            row: Int((row * scale).rounded(.down)), column: Int((column * scale).rounded(.down))
                        ))
                    }
                }
            }
        }
        return cells
    }
}
