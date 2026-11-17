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
    public static func compute(_ root: DirNode) {
        if let groups = root.groups {
            resolve(groups, root: root)
            root.groups = nil
        }
        rollUp(root)
    }

    private static func resolve(_ groups: GroupTable, root: DirNode) {
        groups.forEachInode { _, g in
            guard g.seen >= g.expected else { return }
            g.lca.ownCredit += g.credit
            g.lca.hardLinkCredit += g.alloc
        }
        groups.forEachClone { g in
            // Hard-linked clone members are never registered, so such groups stay incomplete.
            guard g.seen >= g.expected else { return }
            g.lca.ownCredit += g.credit
        }

        // Named hard-linked files report how many of their links escape the scan.
        var stack = [root]
        while let d = stack.popLast() {
            stack.append(contentsOf: d.dirs)
            for i in d.files.indices where d.files[i].isHardLinked {
                if let g = groups.inode(d.files[i].fileID), g.expected > g.seen {
                    d.files[i].linksOutsideScan = g.expected - g.seen
                }
            }
        }
    }

    private static func rollUp(_ root: DirNode) {
        var order: [DirNode] = []
        var subtreeHardLinkCredit: [ObjectIdentifier: Int64] = [:]
        var stack = [root]
        while let d = stack.popLast() {
            order.append(d)
            d.reportedSize = d.ownReported
            d.reclaimableSize = d.ownCredit
            d.logicalSize = d.ownLogical
            d.itemCount = d.ownItems + d.dirs.count
            d.hardLinkSharedSize = d.ownHardLinkAlloc
            if d.hardLinkCredit != 0 { subtreeHardLinkCredit[ObjectIdentifier(d)] = d.hardLinkCredit }
            stack.append(contentsOf: d.dirs)
        }
        // Children always come after their parent in `order`.
        for d in order.reversed() {
            guard let p = d.parent else { continue }
            p.reportedSize += d.reportedSize
            p.reclaimableSize += d.reclaimableSize
            p.logicalSize += d.logicalSize
            p.itemCount += d.itemCount
            p.hardLinkSharedSize += d.hardLinkSharedSize
            if let c = subtreeHardLinkCredit[ObjectIdentifier(d)] {
                subtreeHardLinkCredit[ObjectIdentifier(p), default: 0] += c
            }
        }
        for d in order {
            let credit = subtreeHardLinkCredit[ObjectIdentifier(d)] ?? 0
            d.hardLinkSharedSize = max(0, d.hardLinkSharedSize - credit)
            d.cloneSharedSize = max(0, d.sharedSize - d.hardLinkSharedSize)
        }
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

    /// Drops deleted items from the tree and re-totals once. Shared data whose remaining copies are
    /// now all inside one folder is not re-credited, so totals stay a lower bound until a rescan.
    public static func remove(_ items: [ScanItem], root: DirNode) {
        for item in items {
            switch item {
            case .dir(let d): d.parent?.detachChild(d)
            case .file(let f, let p): p.removeFile(named: f.name)
            case .smallFiles: continue
            }
        }
        rollUp(root)
    }
}
