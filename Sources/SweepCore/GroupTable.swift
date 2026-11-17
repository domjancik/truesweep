import os

/// Hard-link inodes and APFS clone groups seen during a scan, one entry per inode or clone id
/// rather than per path. Workers write into it concurrently; shards keep lock contention low.
final class GroupTable: @unchecked Sendable {
    struct Group {
        var seen: UInt32
        let expected: UInt32
        /// Bytes freed once every member is deleted.
        let credit: Int64
        /// Allocated size of one member, for the hard-link breakdown.
        let alloc: Int64
        unowned(unsafe) var lca: DirNode
    }

    private final class Shard {
        var lock = os_unfair_lock()
        var inodes: [UInt64: Group] = [:]
        var clones: [UInt64: Group] = [:]
    }

    private let shards: [Shard] = (0..<64).map { _ in Shard() }

    private func shard(_ key: UInt64) -> Shard {
        shards[Int((key &* 0x9E37_79B9_7F4A_7C15) >> 58)]
    }

    func addHardLink(fileID: UInt64, linkCount: UInt32, exclusive: Int64, alloc: Int64, at dir: DirNode) {
        let s = shard(fileID)
        os_unfair_lock_lock(&s.lock)
        Self.add(&s.inodes, key: fileID, expected: linkCount, credit: exclusive, alloc: alloc, at: dir)
        os_unfair_lock_unlock(&s.lock)
    }

    func addClone(cloneID: UInt64, refCount: UInt32, shared: Int64, at dir: DirNode) {
        let s = shard(cloneID)
        os_unfair_lock_lock(&s.lock)
        Self.add(&s.clones, key: cloneID, expected: refCount, credit: shared, alloc: 0, at: dir)
        os_unfair_lock_unlock(&s.lock)
    }

    private static func add(
        _ table: inout [UInt64: Group], key: UInt64, expected: UInt32, credit: Int64, alloc: Int64, at dir: DirNode
    ) {
        if var g = table[key] {
            g.seen += 1
            g.lca = Aggregator.lowestCommonAncestor(g.lca, dir)
            table[key] = g
        } else {
            table[key] = Group(seen: 1, expected: expected, credit: credit, alloc: alloc, lca: dir)
        }
    }

    func forEachInode(_ body: (UInt64, Group) -> Void) {
        for s in shards { for (k, g) in s.inodes { body(k, g) } }
    }

    func forEachClone(_ body: (Group) -> Void) {
        for s in shards { for g in s.clones.values { body(g) } }
    }

    func inode(_ fileID: UInt64) -> Group? {
        shard(fileID).inodes[fileID]
    }
}
