import Darwin
import Foundation

/// Keeps a scanned tree current by re-reading single folders instead of the whole root.
///
/// A refresh re-reads one folder: *deep* reads its whole subtree again, *shallow* reads only
/// its own entries, keeps subfolders it already has and reads new ones in full. Either way the
/// folder's old members leave every hard-link and clone group, the fresh ones join, each touched
/// group's credit moves to the lowest common ancestor of its members, and the folder's
/// ancestors are re-totalled up to the root.
///
/// Reading (`Refresh.read`) runs on any thread and touches only new nodes; everything else must
/// run on the one thread that owns the tree (the app's main thread).
public final class LiveTree {
    public let root: DirNode
    let groups: GroupTable
    let keepFilesAbove: Int64
    /// Subtrees dropped by the refreshes applied since the last `prepare`. Kept alive one more
    /// round, so a row snapshot still holding one of their nodes can read its parent chain
    /// until the next redraw.
    private var retired: [DirNode] = []
    /// Set when a refresh found a new link or clone of a file the tree cannot locate (one folded
    /// into a folder's small-file total). That file's folder still counts it as unshared, so
    /// Real can be overstated there until a rescan.
    public private(set) var needsRescan = false

    /// Frees the groups a tree keeps for refreshing, for a scan that will not be refreshed.
    /// Deleting from the tree afterwards works as it does without groups.
    public static func release(_ root: DirNode) { root.groups = nil }

    /// `root` must have been through `Aggregator.compute`, from a scan that
    /// `canRefreshBranches`.
    public init(root: DirNode, keepFilesAbove: Int64 = 1_000_000) {
        self.root = root
        self.groups = root.groups ?? GroupTable()
        root.groups = groups
        self.keepFilesAbove = keepFilesAbove
    }

    public final class Refresh: @unchecked Sendable {
        public let target: DirNode
        public let path: String
        public let deep: Bool
        let scanner: DiskScanner
        /// Subfolders listed but not read, because the tree already had them.
        let skipped: Set<String>

        init(target: DirNode, path: String, deep: Bool, scanner: DiskScanner, skipped: Set<String>) {
            self.target = target
            self.path = path
            self.deep = deep
            self.scanner = scanner
            self.skipped = skipped
        }

        /// Reads the folder from disk. Safe off the tree's thread.
        public func read() { scanner.run() }
        public func cancel() { scanner.cancel() }
    }

    public func prepare(_ target: DirNode, deep: Bool, threads: Int = 4) -> Refresh {
        retired = []
        let skip = deep ? Set<String>() : Set(target.dirs.map(\.name))
        let path = target === root ? root.name : target.path
        let scanner = DiskScanner(branch: target, path: path, skipChildren: skip,
                                  keepFilesAbove: keepFilesAbove, threads: deep ? threads : 1)
        return Refresh(target: target, path: path, deep: deep, scanner: scanner, skipped: skip)
    }

    /// Reads and applies in one call. For tests and the CLI.
    @discardableResult
    public func refresh(_ target: DirNode, deep: Bool) -> [DirNode] {
        let r = prepare(target, deep: deep)
        r.read()
        return apply(r)
    }

    /// Merges a finished read into the tree. Returns the directories outside the refreshed
    /// folder that hold members of groups whose size changed: their link counts or clone
    /// refcounts changed too, so the caller should refresh them (shallow) as well.
    @discardableResult
    public func apply(_ r: Refresh) -> [DirNode] {
        let t = r.target
        let fresh = r.scanner.root
        guard !t.isDetached, !r.scanner.isCancelled else { return [] }
        if fresh.readError == ENOENT || fresh.readError == ENOTDIR, t.parent != nil {
            // The folder itself is gone.
            let followUps = Aggregator.remove([.dir(t)], root: root)
            retired.append(t)
            return followUps
        }

        // Which subfolders leave the tree, and which stay as they are.
        let freshNames = Set(fresh.dirs.map(\.name))
        var kept: [String: DirNode] = [:]
        var dropped: [DirNode] = []
        for c in t.dirs {
            if !r.deep && freshNames.contains(c.name) && kept[c.name] == nil {
                kept[c.name] = c
            } else {
                dropped.append(c)
            }
        }

        // Group sizes before the change, to tell which groups the refresh changed.
        var oldKeys = Set(t.groupKeys)
        for d in dropped { Self.forEachNode(d) { oldKeys.formUnion($0.groupKeys) } }
        let newKeys = r.scanner.groups.allKeys()
        var before: [GroupKey: (Int, UInt32)] = [:]
        for key in oldKeys.union(newKeys) {
            if let g = groups.group(key) { before[key] = (g.members.count, g.expected) }
        }

        // Out with the old members.
        for key in t.groupKeys { groups.removeMember(key, in: t) }
        var touched = oldKeys
        for d in dropped { touched.formUnion(Aggregator.detachMembers(of: d, groups: groups)) }

        // In with the fresh listing. Subfolders scanned under the stand-in move to `t`.
        t.files = fresh.files
        t.small = fresh.small
        t.readError = fresh.readError
        t.ownCredit = fresh.ownCredit
        t.ownHardLinkAlloc = fresh.ownHardLinkAlloc
        t.groupKeys = fresh.groupKeys
        var added: [DirNode] = []
        // A skipped folder that left the tree since `prepare` arrives unread: read it next.
        var unread: [DirNode] = []
        t.dirs = fresh.dirs.map { c in
            if let old = kept[c.name] { return old }
            t.adopt(c)
            added.append(c)
            if r.skipped.contains(c.name) { unread.append(c) }
            return c
        }
        touched.formUnion(groups.merge(r.scanner.groups, replacing: fresh, with: t))

        let changed = groups.settle(touched)
        for c in added { Aggregator.rollUp(c) }
        Aggregator.retotal(changed + [t])
        retired += dropped

        // Members outside the refreshed folder whose group gained or lost paths.
        var inside = Set<ObjectIdentifier>([ObjectIdentifier(t)])
        for c in added { Self.forEachNode(c) { inside.insert(ObjectIdentifier($0)) } }
        var followUps: [ObjectIdentifier: DirNode] = [:]
        for c in unread { followUps[ObjectIdentifier(c)] = c }
        var missing = Set<GroupKey>()
        for key in touched {
            let g = groups.group(key)
            let now = (g?.members.count ?? 0, g?.expected ?? 0)
            if let was = before[key], was.0 == now.0, was.1 == now.1 { continue }
            for m in g?.members ?? [] {
                let d = m.takeUnretainedValue()
                if !inside.contains(ObjectIdentifier(d)) { followUps[ObjectIdentifier(d)] = d }
            }
            // A new link or clone of a file the group does not know about yet: that file sits
            // in some folder that had no change of its own and still counts it as unshared.
            if let g, g.members.count < Int(g.expected) {
                let shortBefore = before[key].map { Int($0.1) - $0.0 } ?? 0
                if Int(g.expected) - g.members.count > shortBefore { missing.insert(key) }
            }
        }
        if !missing.isEmpty {
            let found = locate(missing, skipping: inside)
            for d in found.dirs { followUps[ObjectIdentifier(d)] = d }
            if found.keys.count < missing.count { needsRescan = true }
        }
        return Array(followUps.values)
    }

    /// Finds folders holding named files that belong to `keys` without being members yet, by
    /// file id (hard links) or clone id (clones). Files folded into small-file totals keep no ids.
    private func locate(_ keys: Set<GroupKey>, skipping inside: Set<ObjectIdentifier>) -> (dirs: [DirNode], keys: Set<GroupKey>) {
        var dirs: [DirNode] = []
        var found = Set<GroupKey>()
        Self.forEachNode(root) { d in
            guard !inside.contains(ObjectIdentifier(d)) else { return }
            var hit = false
            for f in d.files where f.kind == .file {
                for key in [GroupKey.inode(f.fileID), .clone(f.cloneID)] where keys.contains(key) {
                    found.insert(key)
                    hit = true
                }
            }
            if hit { dirs.append(d) }
        }
        return (dirs, found)
    }

    static func forEachNode(_ top: DirNode, _ body: (DirNode) -> Void) {
        var stack = [top]
        while let d = stack.popLast() {
            body(d)
            stack.append(contentsOf: d.dirs)
        }
    }

    // MARK: Turning changed paths into refreshes

    public struct Change: Sendable {
        public var path: String
        /// Everything below `path` may have changed (FSEvents `MustScanSubDirs`).
        public var deep: Bool
        public init(path: String, deep: Bool) {
            self.path = path
            self.deep = deep
        }
    }

    public enum Plan {
        case refresh([(node: DirNode, deep: Bool)])
        case rescanAll
    }

    /// The deepest folder in the tree on the way to `path`, and whether it is `path` itself.
    public func nearestNode(to path: String) -> (node: DirNode, exact: Bool)? {
        let base = root.name
        if path == base { return (root, true) }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        var d = root
        let parts = path.dropFirst(prefix.count).split(separator: "/")
        for (i, part) in parts.enumerated() {
            guard let next = d.dirs.first(where: { $0.name == part }) else { return (d, false) }
            d = next
            if i == parts.count - 1 { return (d, true) }
        }
        return (d, true)
    }

    /// Coalesces changed folders into as few refreshes as keep the tree exact.
    /// A folder the tree does not know yet is found by refreshing its nearest known ancestor.
    /// Past `limit` targets, targets merge into deep refreshes of shared ancestors, so a burst
    /// such as `bun install` costs a few subtree scans instead of thousands of refreshes.
    public func plan(_ changes: [Change], limit: Int = 128) -> Plan {
        var targets: [ObjectIdentifier: (node: DirNode, deep: Bool)] = [:]
        for c in changes {
            // Another volume mounted inside the tree is not scanned, so its changes are not ours.
            guard let (node, exact) = nearestNode(to: c.path), !node.isMountPoint else { continue }
            if node === root && c.deep { return .rescanAll }
            let deep = c.deep && exact
            let id = ObjectIdentifier(node)
            targets[id] = (node, deep || (targets[id]?.deep ?? false))
        }
        var list = Array(targets.values)
        // A deep refresh covers everything below it.
        let deepNodes = Set(list.filter(\.deep).map { ObjectIdentifier($0.node) })
        list.removeAll { t in
            var x = t.node.parent
            while let p = x {
                if deepNodes.contains(ObjectIdentifier(p)) { return true }
                x = p.parent
            }
            return false
        }
        guard list.count > limit else { return .refresh(list) }

        // Too many: climb until the targets fit in a few deep refreshes.
        let maxDepth = list.map(\.node.depth).max() ?? 0
        for depth in stride(from: maxDepth - 1, through: root.depth + 1, by: -1) {
            var clustered: [ObjectIdentifier: DirNode] = [:]
            for t in list {
                var n = t.node
                while n.depth > depth, let p = n.parent { n = p }
                clustered[ObjectIdentifier(n)] = n
            }
            if clustered.count <= max(1, limit / 8) {
                return .refresh(clustered.values.map { ($0, true) })
            }
        }
        return .rescanAll
    }
}
