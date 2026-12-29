import Foundation

/// Keeps saved roads under their size limit, giving up first what no saved trip needs.
enum RoadShelf {

    /// How much a file is needed, least first.
    enum Need: Int, Comparable, Sendable {
        /// Every tile in it has a newer copy.
        case replaced
        case unplanned
        case ahead
        case savedRoutes
        case driving

        static func < (a: Need, b: Need) -> Bool { a.rawValue < b.rawValue }
    }

    /// Written by whoever plans the ahead-of-time roads, so that a drive knows what to spare.
    struct Kept: Codable, Sendable, Equatable {
        var savedRoutes: Set<RoadTile> = []
        var ahead: Set<RoadTile> = []

        private static func url(in directory: URL) -> URL { directory.appendingPathComponent("kept.json") }

        static func read(in directory: URL) -> Kept {
            (try? Data(contentsOf: url(in: directory))).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
        }

        static func forget(in directory: URL) {
            try? FileManager.default.removeItem(at: url(in: directory))
        }

        func write(in directory: URL) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.url(in: directory), options: .atomic) }
        }
    }

    static func newestCopies(in files: [RoadDataCache.SavedFile]) -> [RoadTile: Date] {
        var newest: [RoadTile: Date] = [:]
        for file in files {
            for tile in file.tiles { newest[tile] = max(newest[tile] ?? .distantPast, file.fetchedAt) }
        }
        return newest
    }

    static func removals(
        from files: [RoadDataCache.SavedFile],
        limit: Int,
        driving: Set<RoadTile>,
        kept: Kept,
        givingUp most: Need
    ) -> [RoadDataCache.SavedFile] {
        var total = files.reduce(0) { $0 + $1.bytes }
        guard total > limit else { return [] }
        var claimed = Set<RoadTile>()
        let ranked = files.sorted { $0.fetchedAt > $1.fetchedAt }.map { file -> (file: RoadDataCache.SavedFile, need: Need) in
            let own = file.tiles.subtracting(claimed)
            claimed.formUnion(own)
            if own.isEmpty { return (file, .replaced) }
            if !own.isDisjoint(with: driving) { return (file, .driving) }
            if !own.isDisjoint(with: kept.savedRoutes) { return (file, .savedRoutes) }
            return (file, own.isDisjoint(with: kept.ahead) ? .unplanned : .ahead)
        }
        var out: [RoadDataCache.SavedFile] = []
        for (file, need) in ranked.reversed().sorted(by: { $0.need < $1.need }) where need <= most && need != .driving {
            guard total > limit else { break }
            total -= file.bytes
            out.append(file)
        }
        return out
    }

    /// Deletes down to the limit and returns the tiles that are gone.
    @discardableResult
    static func trim(
        _ cache: RoadDataCache, to limit: Int, driving: Set<RoadTile>, givingUp most: Need
    ) -> Set<RoadTile> {
        let files = cache.savedFiles()
        guard files.reduce(0, { $0 + $1.bytes }) > limit else { return [] }
        let doomed = removals(
            from: files, limit: limit, driving: driving, kept: .read(in: cache.directory), givingUp: most
        )
        guard !doomed.isEmpty else { return [] }
        for file in doomed { try? FileManager.default.removeItem(at: file.url) }
        let gone = Set(doomed.map(\.url))
        let left = files.filter { !gone.contains($0.url) }.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }
        return doomed.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) }.subtracting(left)
    }
}
