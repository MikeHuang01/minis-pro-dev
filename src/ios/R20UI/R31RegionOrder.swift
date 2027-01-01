/// Local display order only; account pool assignments remain keyed by region.
enum R31RegionOrder {
    static func decode(_ stored: String) -> [R25Region] {
        let saved = stored.split(separator: ",").compactMap { R25Region(rawValue: String($0)) }
        var seen = Set<R25Region>()
        return (saved + R25Region.allCases).filter { seen.insert($0).inserted }
    }

    static func encode(_ order: [R25Region]) -> String {
        order.map { $0.rawValue }.joined(separator: ",")
    }
}
