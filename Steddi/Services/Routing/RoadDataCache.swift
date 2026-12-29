import Foundation
import CryptoKit

/// Files on disk, in two kinds: road data exactly as downloaded, with the tiles it covers, and
/// finished graphs named by the tiles they were built for.
struct RoadDataCache: Sendable {

    struct Download: Sendable {
        let fetchedAt: Date
        let tiles: Set<RoadTile>
        let roads: OverpassGraphResponse
    }

    /// A download as its file describes it, without opening the roads inside.
    struct SavedFile: Sendable {
        let url: URL
        let fetchedAt: Date
        let tiles: Set<RoadTile>
        let bytes: Int
    }

    private struct Header: Codable {
        let fetchedAt: Date
        let tiles: [RoadTile]
    }

    static let timeToLive: TimeInterval = 30 * 24 * 3600
    private static let magic = Data("SRD1".utf8)
    private static let timestampBytes = 8

    let directory: URL
    /// Nil when the owner of the folder decides what to give up.
    var maxFiles: Int? = 40

    // MARK: - Finished graphs

    static func key(for tiles: Set<RoadTile>) -> String {
        let text = tiles.map { "\($0.tier),\($0.row),\($0.column)" }.sorted().joined(separator: ";")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func graphURL(_ tiles: Set<RoadTile>) -> URL {
        directory.appendingPathComponent("\(Self.key(for: tiles)).srg")
    }

    func graph(for tiles: Set<RoadTile>, now: Date, allowExpired: Bool = false) -> (graph: RoadGraph, fetchedAt: Date)? {
        guard let data = try? Data(contentsOf: graphURL(tiles)), data.count > Self.timestampBytes else { return nil }
        let millis = data.prefix(Self.timestampBytes).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let fetchedAt = Date(timeIntervalSince1970: Double(millis) / 1000)
        guard allowExpired || now.timeIntervalSince(fetchedAt) < Self.timeToLive,
              let graph = RoadGraphSerializer.deserialize(Data(data.dropFirst(Self.timestampBytes))) else { return nil }
        return (graph, fetchedAt)
    }

    func save(_ graph: RoadGraph, for tiles: Set<RoadTile>, fetchedAt: Date) {
        let millis = UInt64(max(0, fetchedAt.timeIntervalSince1970 * 1000).rounded())
        var data = Data((0..<Self.timestampBytes).reversed().map { UInt8(truncatingIfNeeded: millis >> UInt64($0 * 8)) })
        data.append(RoadGraphSerializer.serialize(graph))
        write(data, to: graphURL(tiles))
    }

    // MARK: - Downloads

    /// Saved downloads that together cover as much of `tiles` as possible, newest first.
    func downloads(covering tiles: Set<RoadTile>, now: Date, allowExpired: Bool = false) -> [Download] {
        var missing = tiles
        var chosen: [Download] = []
        for file in savedFiles() where allowExpired || now.timeIntervalSince(file.fetchedAt) < Self.timeToLive {
            guard !missing.isDisjoint(with: file.tiles), let roads = roads(in: file) else { continue }
            chosen.append(Download(fetchedAt: file.fetchedAt, tiles: file.tiles, roads: roads))
            missing.subtract(file.tiles)
            if missing.isEmpty { break }
        }
        return chosen
    }

    /// Every download on disk, newest first.
    func savedFiles() -> [SavedFile] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "roads" }.compactMap { url -> SavedFile? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let (header, _) = Self.header(of: data) else { return nil }
            return SavedFile(url: url, fetchedAt: header.fetchedAt, tiles: Set(header.tiles), bytes: data.count)
        }.sorted { $0.fetchedAt > $1.fetchedAt }
    }

    func roads(in file: SavedFile) -> OverpassGraphResponse? {
        autoreleasepool {
            guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe),
                  let (_, bodyStart) = Self.header(of: data),
                  let raw = try? (Data(data.dropFirst(bodyStart)) as NSData).decompressed(using: .lzfse) as Data
            else { return nil }
            return try? JSONDecoder().decode(OverpassGraphResponse.self, from: raw)
        }
    }

    func save(raw: Data, tiles: Set<RoadTile>, fetchedAt: Date) {
        guard let header = try? JSONEncoder().encode(Header(fetchedAt: fetchedAt, tiles: Array(tiles))),
              let body = try? (raw as NSData).compressed(using: .lzfse) as Data else { return }
        var data = Self.magic
        data.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: header.count >> ($0 * 8)) })
        data.append(header)
        data.append(body)
        write(data, to: directory.appendingPathComponent("\(UUID().uuidString).roads"))
    }

    private static func header(of data: Data) -> (header: Header, bodyStart: Int)? {
        let prefix = magic.count + 4
        guard data.count > prefix, data.prefix(magic.count) == magic else { return nil }
        let length = data.dropFirst(magic.count).prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        guard length <= data.count - prefix,
              let header = try? JSONDecoder().decode(Header.self, from: Data(data.dropFirst(prefix).prefix(length)))
        else { return nil }
        return (header, prefix + length)
    }

    // MARK: - Files

    private func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        removeOldestFiles()
    }

    private func removeOldestFiles() {
        let key = URLResourceKey.contentModificationDateKey
        guard let maxFiles,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key]),
              files.count > maxFiles else { return }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast
        }
        let newestFirst = files.map { (url: $0, date: modified($0)) }.sorted { $0.date > $1.date }
        for file in newestFirst.dropFirst(maxFiles) { try? FileManager.default.removeItem(at: file.url) }
    }
}
