import Foundation

/// Turns a scanned tree into per-directory "reported" vs "reclaimable" sizes.
///
/// Reclaimable(D) is what the volume gets back when D is deleted:
/// - an unshared file frees its APFS private size (bytes not shared with clones or snapshots);
/// - a hard-linked inode frees its private size only when every link lives inside D,
///   so its credit sits at the lowest common ancestor of all its links;
/// - a pure clone group (same clone id) additionally frees its shared blocks when every member
///   lives inside D, credited at the members' lowest common ancestor.
/// Anything that cannot be proven to free stays out, so the number is a lower bound.
public enum Aggregator {
    /// Credits shared groups and totals the tree. The group table stays on the root, so
    /// `LiveTree` can later refresh a branch and move credit where it belongs.
    public static func compute(_ root: DirNode) {
        if let groups = root.groups {
            groups.settle(groups.allKeys())
        }
        rollUp(root)
    }

    /// Recomputes every node's sums below and including `top`, children before parents.
    /// Walks depth first with one entry per level, so a 14-million-folder tree needs no list
    /// of every node.
    static func rollUp(_ top: DirNode) {
        var stack: [(node: DirNode, next: Int)] = [(top, 0)]
        while let last = stack.indices.last {
            let (d, i) = stack[last]
            if i < d.dirs.count {
                stack[last].next = i + 1
                stack.append((d.dirs[i], 0))
            } else {
                d.retotal()
                stack.removeLast()
            }
        }
    }

    /// Re-totals `nodes` and every ancestor up to the root, deepest first, so each one sums
    /// children that are already current.
    static func retotal(_ nodes: [DirNode]) {
        var pending: [ObjectIdentifier: DirNode] = [:]
        for n in nodes where !n.isDetached {
            var x: DirNode? = n
            while let d = x, pending.updateValue(d, forKey: ObjectIdentifier(d)) == nil { x = d.parent }
        }
        for d in pending.values.sorted(by: { $0.depth > $1.depth }) { d.retotal() }
    }

    static func lowestCommonAncestor(_ a: DirNode, _ b: DirNode) -> DirNode {
        var x = a, y = b
        while x.depth > y.depth, let p = x.parent { x = p }
        while y.depth > x.depth, let p = y.parent { y = p }
        while x !== y, let px = x.parent, let py = y.parent {
            x = px
            y = py
        }
        return x
    }

    /// Drops deleted items from the tree, moves the credit of every group they belonged to,
    /// and re-totals the affected branches. Returns the directories outside the deleted items
    /// that hold other members of those groups: their link counts and refcounts dropped, so
    /// re-reading them (`LiveTree.refresh`) makes the totals exact again.
    @discardableResult
    public static func remove(_ items: [ScanItem], root: DirNode) -> [DirNode] {
        var touched = Set<GroupKey>()
        var changed: [DirNode] = []
        for item in items {
            switch item {
            case .dir(let d):
                guard let p = d.parent, !d.isDetached else { continue }
                p.detachChild(d)
                touched.formUnion(detachMembers(of: d, groups: root.groups))
                changed.append(p)
            case .file(let f, let p):
                guard let removed = p.removeFile(named: f.name) else { continue }
                if let key = groupKey(of: removed), let groups = root.groups {
                    groups.removeMember(key, in: p)
                    if let i = p.groupKeys.firstIndex(of: key) { p.groupKeys.remove(at: i) }
                    touched.insert(key)
                }
                changed.append(p)
            case .smallFiles: continue
            }
        }
        guard let groups = root.groups else {
            rollUp(root)
            return []
        }
        changed += groups.settle(touched)
        retotal(changed)
        return membersOf(touched, groups: groups)
    }

    static func groupKey(of f: FileEntry) -> GroupKey? {
        if f.isHardLinked { return .inode(f.fileID) }
        if f.isCloneGroupMember { return .clone(f.cloneID) }
        return nil
    }

    /// Marks a subtree detached and removes its members from `groups`. Returns the keys touched.
    static func detachMembers(of top: DirNode, groups: GroupTable?) -> Set<GroupKey> {
        var touched = Set<GroupKey>()
        var stack = [top]
        while let d = stack.popLast() {
            d.isDetached = true
            for key in d.groupKeys {
                groups?.removeMember(key, in: d)
                touched.insert(key)
            }
            stack.append(contentsOf: d.dirs)
        }
        return touched
    }

    /// Directories that still hold members of `keys`.
    static func membersOf<Keys: Sequence>(_ keys: Keys, groups: GroupTable) -> [DirNode] where Keys.Element == GroupKey {
        var out: [ObjectIdentifier: DirNode] = [:]
        for key in keys {
            for m in groups.group(key)?.members ?? [] {
                let d = m.takeUnretainedValue()
                out[ObjectIdentifier(d)] = d
            }
        }
        return Array(out.values)
    }
}
