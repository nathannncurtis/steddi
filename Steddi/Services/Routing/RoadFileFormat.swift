import CryptoKit
import Foundation

/// Reads the files `tools/road-files` builds from OpenStreetMap.
enum RoadFileFormat {
    static let version = 1
    static let cellsPerDegree = 100
    static let cellsPerSquare = 10
    static let cameraLayer: UInt8 = 4
    static let coordinateUnits = 10_000_000.0
}

struct RoadFileManifest: Decodable, Sendable {
    struct File: Decodable, Sendable {
        let file: String
        let bytes: Int
        let sha256: String

        /// A name is only ever a file beside the manifest.
        var isPlain: Bool { !file.isEmpty && !file.hasPrefix(".") && !file.contains("/") && !file.contains("\\") }
    }

    struct Region: Decodable, Sendable {
        let south: Double
        let west: Double
        let north: Double
        let east: Double
        let pack: File
        let index: File

        func overlaps(_ square: RoadSquare) -> Bool {
            let scale = Double(RoadFileFormat.cellsPerDegree / RoadFileFormat.cellsPerSquare)
            let row = Double(square.row), column = Double(square.column)
            return row + 1 > south * scale && row < north * scale && column + 1 > west * scale && column < east * scale
        }
    }

    let format: Int
    let regions: [Region]
}

/// One 0.1 degree square, counted from the equator and Greenwich.
struct RoadSquare: Hashable, Sendable {
    let row: Int
    let column: Int
}

/// One 0.01 degree cell, the finest road tile.
struct RoadCell: Hashable, Sendable {
    let row: Int
    let column: Int

    var square: RoadSquare {
        RoadSquare(row: Self.floorDivide(row), column: Self.floorDivide(column))
    }

    /// Bit in a block's coverage mask.
    var place: Int {
        (row - square.row * RoadFileFormat.cellsPerSquare) * RoadFileFormat.cellsPerSquare
            + column - square.column * RoadFileFormat.cellsPerSquare
    }

    private static func floorDivide(_ value: Int) -> Int {
        let size = RoadFileFormat.cellsPerSquare
        return value >= 0 ? value / size : -((size - 1 - value) / size)
    }
}

struct RoadBlockKey: Hashable, Sendable {
    let layer: UInt8
    let square: RoadSquare
}

struct RoadFileIndex: Sendable {
    struct Entry: Sendable {
        /// Which cells of the square lie inside the source area; a road may be missing in the others.
        let covered: [UInt8]
        let offset: Int
        let length: Int
        let check: Data

        func covers(_ cell: RoadCell) -> Bool {
            let place = cell.place
            return covered[place / 8] >> UInt8(place % 8) & 1 == 1
        }
    }

    private static let magic = Data("SRI1".utf8)
    private static let entryBytes = 50
    private static let maskBytes = 13
    private static let checkBytes = 16

    let entries: [RoadBlockKey: Entry]

    init?(_ data: Data) {
        guard data.prefix(4) == Self.magic,
              let raw = try? (Data(data.dropFirst(4)) as NSData).decompressed(using: .zlib) as Data else { return nil }
        var reader = RoadFileReader(raw)
        guard let count = reader.fixed(UInt32.self), Int(count) * Self.entryBytes == raw.count - 4 else { return nil }
        var entries: [RoadBlockKey: Entry] = [:]
        entries.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let layer = reader.byte(),
                  let row = reader.fixed(Int32.self), let column = reader.fixed(Int32.self),
                  let covered = reader.bytes(Self.maskBytes),
                  let offset = reader.fixed(UInt64.self).flatMap({ Int(exactly: $0) }),
                  let length = reader.fixed(UInt32.self),
                  let check = reader.bytes(Self.checkBytes) else { return nil }
            entries[RoadBlockKey(layer: layer, square: RoadSquare(row: Int(row), column: Int(column)))] = Entry(
                covered: [UInt8](covered), offset: offset, length: Int(length), check: check
            )
        }
        self.entries = entries
    }
}

/// The roads or cameras of one square.
struct RoadBlock: Sendable {
    let elements: [OverpassGraphResponse.Element]

    static func checksum(_ data: Data) -> Data { Data(SHA256.hash(data: data).prefix(16)) }

    static func fullChecksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init?(compressed: Data) {
        guard let raw = try? (compressed as NSData).decompressed(using: .zlib) as Data else { return nil }
        self.init(raw)
    }

    init?(_ data: Data) {
        var reader = RoadFileReader(data)
        guard reader.count() == RoadFileFormat.version, let stringCount = reader.count(atLeast: 1) else { return nil }
        var strings: [String] = []
        strings.reserveCapacity(stringCount)
        for _ in 0..<stringCount {
            guard let size = reader.count(), let raw = reader.bytes(size),
                  let text = String(data: raw, encoding: .utf8) else { return nil }
            strings.append(text)
        }
        func readText() -> String? {
            guard let index = reader.count(), index < strings.count else { return nil }
            return strings[index]
        }
        func readTags() -> [String: String]? {
            guard let count = reader.count(atLeast: 2) else { return nil }
            var tags: [String: String] = [:]
            for _ in 0..<count {
                guard let key = readText(), let value = readText() else { return nil }
                tags[key] = value
            }
            return tags
        }

        var elements: [OverpassGraphResponse.Element] = []
        guard let nodeCount = reader.count(atLeast: 4) else { return nil }
        elements.reserveCapacity(nodeCount)
        var nodeIDs: [Int64] = []
        nodeIDs.reserveCapacity(nodeCount)
        var id: Int64 = 0, lat: Int64 = 0, lon: Int64 = 0
        for _ in 0..<nodeCount {
            guard reader.add(to: &id), reader.add(to: &lat), reader.add(to: &lon), let tags = readTags() else { return nil }
            nodeIDs.append(id)
            elements.append(.init(
                type: "node", id: id, tags: tags.isEmpty ? nil : tags, nodes: nil,
                lat: Double(lat) / RoadFileFormat.coordinateUnits, lon: Double(lon) / RoadFileFormat.coordinateUnits
            ))
        }

        guard let wayCount = reader.count(atLeast: 3) else { return nil }
        id = 0
        var place: Int64 = 0
        for _ in 0..<wayCount {
            guard reader.add(to: &id), let tags = readTags(), let count = reader.count(atLeast: 1) else { return nil }
            var nodes: [Int64] = []
            nodes.reserveCapacity(count)
            for _ in 0..<count {
                guard reader.add(to: &place), let index = Int(exactly: place), nodeIDs.indices.contains(index) else {
                    return nil
                }
                nodes.append(nodeIDs[index])
            }
            elements.append(.init(type: "way", id: id, tags: tags, nodes: nodes, lat: nil, lon: nil))
        }

        guard let relationCount = reader.count(atLeast: 3) else { return nil }
        id = 0
        for _ in 0..<relationCount {
            guard reader.add(to: &id), let tags = readTags(), let count = reader.count(atLeast: 3) else { return nil }
            var ref: Int64 = 0
            var members: [OverpassGraphResponse.Member] = []
            for _ in 0..<count {
                guard let kind = reader.byte(), kind < 3, reader.add(to: &ref), let role = readText() else { return nil }
                members.append(.init(type: ["node", "way", "relation"][Int(kind)], ref: ref, role: role))
            }
            elements.append(.init(
                type: "relation", id: id, tags: tags, nodes: nil, lat: nil, lon: nil, members: members
            ))
        }
        self.elements = elements
    }
}

private struct RoadFileReader {
    private let data: [UInt8]
    private var at = 0

    init(_ data: Data) { self.data = [UInt8](data) }

    private var left: Int { data.count - at }

    mutating func byte() -> UInt8? {
        guard at < data.count else { return nil }
        defer { at += 1 }
        return data[at]
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard count >= 0, count <= left else { return nil }
        defer { at += count }
        return Data(data[at..<(at + count)])
    }

    /// Little endian.
    mutating func fixed<T: FixedWidthInteger>(_ type: T.Type) -> T? {
        guard let raw = bytes(T.bitWidth / 8) else { return nil }
        return raw.reversed().reduce(T.zero) { $0 << 8 | T(truncatingIfNeeded: $1) }
    }

    private mutating func varint() -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 64, by: 7) {
            guard let next = byte() else { return nil }
            value |= UInt64(next & 0x7F) << shift
            if next < 0x80 { return value }
        }
        return nil
    }

    /// A count of things that each take at least `bytes`, so a damaged file can't ask for the world.
    mutating func count(atLeast bytes: Int = 0) -> Int? {
        guard let value = varint().flatMap({ Int(exactly: $0) }), bytes == 0 || value <= left / bytes else { return nil }
        return value
    }

    mutating func add(to total: inout Int64) -> Bool {
        guard let raw = varint() else { return false }
        let step = Int64(bitPattern: raw >> 1) ^ -Int64(bitPattern: raw & 1)
        let (sum, overflow) = total.addingReportingOverflow(step)
        total = sum
        return !overflow
    }
}
