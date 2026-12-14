import os

/// Hard-link inodes and APFS clone groups in a tree, one entry per inode or clone id.
/// Each group lists the directories its members sit in, so a refreshed branch can drop and
/// re-add its members and the group's credit can move to its new lowest common ancestor.
/// Workers write into it concurrently during a scan; shards keep lock contention low.
/// Everything else (settling, refreshes) runs on one thread.
///
/// A whole volume can hold tens of millions of clone paths. Past `memberLimit` clone paths
/// stop being listed: the group only counts them and keeps their lowest common ancestor, like
/// a one-shot scan needs, and the table is `overflowed`, too coarse for refreshing branches.
final class GroupTable: @unchecked Sendable {
    struct Group {
        /// Paths the volume reports for the inode or clone id (link count or clone refcount).
        var expected: UInt32
        /// Bytes freed once every member is deleted.
        var credit: Int64
        /// Allocated size of one member, for the hard-link breakdown.
        var alloc: Int64
        /// One entry per member path; a directory holding two links appears twice.
        var members: ContiguousArray<Unmanaged<DirNode>> = []
        /// Clone paths past the table's limit: counted, with their lowest common ancestor.
        var unlisted: UInt32 = 0
        var unlistedAt: Unmanaged<DirNode>?
        /// Where `settle` last put this group's credit, and how much.
        var creditedAt: Unmanaged<DirNode>?
        var creditedAmount: Int64 = 0
        var creditedAlloc: Int64 = 0
    }

    private final class Shard {
        var lock = os_unfair_lock()
        var groups: [GroupKey: Group] = [:]
        var listedClones = 0
        var overflowed = false
    }

    private let shards: [Shard] = (0..<64).map { _ in Shard() }
    private let shardLimit: Int

    init(memberLimit: Int = .max) {
        shardLimit = memberLimit / 64
    }

    /// Some clone paths went uncounted as members: the table cannot follow branch refreshes.
    var overflowed: Bool { shards.contains { $0.overflowed } }

    private func shard(_ key: GroupKey) -> Shard {
        shards[Int((key.raw &* 0x9E37_79B9_7F4A_7C15) >> 58)]
    }

    /// Records one member path. The newest reading of the group's counts wins, so a re-read
    /// member brings a changed link count or refcount with it. Returns false when the path was
    /// only counted (past the limit), so `dir` must not list the key.
    @discardableResult
    func add(_ key: GroupKey, expected: UInt32, credit: Int64, alloc: Int64, at dir: DirNode) -> Bool {
        let s = shard(key)
        os_unfair_lock_lock(&s.lock)
        defer { os_unfair_lock_unlock(&s.lock) }
        if key.isClone {
            if s.listedClones >= shardLimit {
                s.overflowed = true
                var g = s.groups[key] ?? Group(expected: expected, credit: credit, alloc: alloc)
                g.unlisted += 1
                g.unlistedAt = Unmanaged.passUnretained(g.unlistedAt.map { Aggregator.lowestCommonAncestor($0.takeUnretainedValue(), dir) } ?? dir)
                s.groups[key] = g
                return false
            }
            s.listedClones += 1
        }
        Self.append(&s.groups, key, expected: expected, credit: credit, alloc: alloc, member: Unmanaged.passUnretained(dir))
        return true
    }

    private static func append(
        _ table: inout [GroupKey: Group], _ key: GroupKey, expected: UInt32, credit: Int64, alloc: Int64,
        member: Unmanaged<DirNode>
    ) {
        if table[key] == nil {
            table[key] = Group(expected: expected, credit: credit, alloc: alloc)
        } else {
            table[key]!.expected = expected
            table[key]!.credit = credit
            table[key]!.alloc = alloc
        }
        table[key]!.members.append(member)
    }

    /// Drops one member path in `dir`.
    func removeMember(_ key: GroupKey, in dir: DirNode) {
        let s = shard(key)
        guard let i = s.groups[key]?.members.firstIndex(where: { $0.takeUnretainedValue() === dir }) else { return }
        s.groups[key]!.members.remove(at: i)
    }

    /// Moves every member of `other` into this table. Members recorded in `standIn` are
    /// recorded in `target` instead. Returns the keys it touched.
    func merge(_ other: GroupTable, replacing standIn: DirNode, with target: DirNode) -> [GroupKey] {
        var keys: [GroupKey] = []
        for os in other.shards {
            for (key, g) in os.groups {
                keys.append(key)
                let s = shard(key)
                for m in g.members {
                    let member = m.takeUnretainedValue() === standIn ? Unmanaged.passUnretained(target) : m
                    Self.append(&s.groups, key, expected: g.expected, credit: g.credit, alloc: g.alloc, member: member)
                }
            }
        }
        return keys
    }

    func group(_ key: GroupKey) -> Group? {
        shard(key).groups[key]
    }

    var count: Int { shards.reduce(0) { $0 + $1.groups.count } }

    func allKeys() -> [GroupKey] {
        shards.flatMap { Array($0.groups.keys) }
    }

    /// Puts each group's credit at the lowest common ancestor of its members when every member
    /// is in the tree, and takes back credit it placed earlier. Returns the directories whose
    /// `groupCredit` changed; their sums and their ancestors' need re-totalling.
    @discardableResult
    func settle<Keys: Sequence>(_ keys: Keys) -> [DirNode] where Keys.Element == GroupKey {
        var changed: [ObjectIdentifier: DirNode] = [:]
        for key in keys {
            let s = shard(key)
            guard var g = s.groups[key] else { continue }
            if let at = g.creditedAt?.takeUnretainedValue() {
                at.groupCredit -= g.creditedAmount
                at.hardLinkCredit -= g.creditedAlloc
                if !at.isDetached { changed[ObjectIdentifier(at)] = at }
                g.creditedAt = nil
                g.creditedAmount = 0
                g.creditedAlloc = 0
            }
            if g.members.isEmpty && g.unlisted == 0 {
                s.groups[key] = nil
                continue
            }
            // Hard-linked clone members are never registered, so such groups stay incomplete.
            if g.members.count + Int(g.unlisted) >= Int(g.expected) {
                var lca = (g.unlistedAt ?? g.members[0]).takeUnretainedValue()
                for m in g.members { lca = Aggregator.lowestCommonAncestor(lca, m.takeUnretainedValue()) }
                lca.groupCredit += g.credit
                g.creditedAmount = g.credit
                if !key.isClone {
                    lca.hardLinkCredit += g.alloc
                    g.creditedAlloc = g.alloc
                }
                g.creditedAt = Unmanaged.passUnretained(lca)
                changed[ObjectIdentifier(lca)] = lca
            }
            if !key.isClone {
                // Named hard-linked files report how many of their links escape the tree.
                let outside = UInt32(max(0, Int(g.expected) - g.members.count))
                var seen = Set<ObjectIdentifier>()
                for m in g.members {
                    let d = m.takeUnretainedValue()
                    guard seen.insert(ObjectIdentifier(d)).inserted else { continue }
                    for i in d.files.indices where d.files[i].isHardLinked && d.files[i].fileID == key.id {
                        d.files[i].linksOutsideScan = outside
                    }
                }
            }
            s.groups[key] = g
        }
        return Array(changed.values)
    }
}
