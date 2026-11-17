import Foundation

public enum ByteFormat {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    /// Decimal units, matching Finder.
    public static func string(_ bytes: Int64) -> String {
        var v = Double(bytes)
        var i = 0
        while abs(v) >= 1000 && i < units.count - 1 {
            v /= 1000
            i += 1
        }
        return i == 0 ? "\(bytes) B" : String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[i])
    }
}

public enum SortKey: String, CaseIterable, Sendable {
    case reclaimable = "Real"
    case reported = "Reported"
    case shared = "Shared"
    case name = "Name"
}

extension DirNode {
    /// Child directories and files, largest first by `key`.
    public func items(sortedBy key: SortKey) -> [ScanItem] {
        var out: [ScanItem] = dirs.map { .dir($0) }
        out.reserveCapacity(dirs.count + files.count)
        for f in files { out.append(.file(f, parent: self)) }
        if smallFileCount > 0 { out.append(.smallFiles(self)) }
        switch key {
        case .reclaimable: out.sort { ($0.reclaimable, $0.reported) > ($1.reclaimable, $1.reported) }
        case .reported: out.sort { $0.reported > $1.reported }
        case .shared: out.sort { ($0.reported - $0.reclaimable) > ($1.reported - $1.reclaimable) }
        case .name: out.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return out
    }
}
