import Foundation
import Testing
@testable import SweepCore

/// a/orig, a/deep/clone and b/clone are one clone group; b/hard and a/hardlink are one inode;
/// a/plain is unshared. Each file is 2 MB of random data.
private func fixture() throws -> String {
    let root = NSTemporaryDirectory() + "truesweep-live-\(UUID().uuidString)"
    let fm = FileManager.default
    try fm.createDirectory(atPath: root + "/a/deep", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: root + "/b", withIntermediateDirectories: true)
    let blob = Data((0..<2_000_000).map { _ in UInt8.random(in: 0...255) })
    try blob.write(to: URL(fileURLWithPath: root + "/a/orig"))
    try blob.write(to: URL(fileURLWithPath: root + "/b/hard"))
    try blob.write(to: URL(fileURLWithPath: root + "/a/plain"))
    #expect(clonefile(root + "/a/orig", root + "/a/deep/clone", 0) == 0)
    #expect(clonefile(root + "/a/orig", root + "/b/clone", 0) == 0)
    #expect(link(root + "/b/hard", root + "/a/hardlink") == 0)
    return root
}

private func scan(_ path: String, keep: Int64) -> DirNode {
    let root = DiskScanner(rootPath: path, keepFilesAbove: keep).run()
    Aggregator.compute(root)
    return root
}

private func node(_ root: DirNode, _ rel: String) -> DirNode {
    var d = root
    for part in rel.split(separator: "/") { d = d.dirs.first { $0.name == part }! }
    return d
}

/// Applies follow-up refreshes until the tree settles, like the app does.
private func settle(_ live: LiveTree, _ followUps: [DirNode]) {
    var queue = followUps
    var rounds = 0
    while !queue.isEmpty, rounds < 10 {
        queue = queue.flatMap { live.refresh($0, deep: false) }
        rounds += 1
    }
    #expect(queue.isEmpty)
}

/// Every folder's sums and every named file's credit match a fresh scan of the same disk.
private func expectMatchesFreshScan(_ live: DirNode, keep: Int64, sourceLocation: SourceLocation = #_sourceLocation) {
    let fresh = scan(live.name, keep: keep)
    var stack: [(DirNode, DirNode, String)] = [(fresh, live, "/")]
    while let (f, l, rel) = stack.popLast() {
        #expect(f.totals == l.totals, "\(rel): fresh \(f.totals) live \(l.totals)", sourceLocation: sourceLocation)
        #expect(f.hardLinkSharedSize == l.hardLinkSharedSize, "\(rel) hard-link shared", sourceLocation: sourceLocation)
        #expect(f.cloneSharedSize == l.cloneSharedSize, "\(rel) clone shared", sourceLocation: sourceLocation)
        #expect(Set(f.dirs.map(\.name)) == Set(l.dirs.map(\.name)), "\(rel) folders", sourceLocation: sourceLocation)
        for ff in f.files {
            let lf = l.files.first { $0.name == ff.name }
            #expect(lf?.reclaimable == ff.reclaimable && lf?.linksOutsideScan == ff.linksOutsideScan,
                    "\(rel)\(ff.name)", sourceLocation: sourceLocation)
        }
        for fc in f.dirs {
            if let lc = l.dirs.first(where: { $0.name == fc.name }) { stack.append((fc, lc, rel + fc.name + "/")) }
        }
    }
}

@Test(arguments: [Int64(0), 100_000_000])
func refreshingUnchangedBranchesChangesNothing(keep: Int64) throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = scan(path, keep: keep)
    let live = LiveTree(root: root, keepFilesAbove: keep)
    let before = root.totals
    #expect(live.refresh(node(root, "a"), deep: true).isEmpty)
    #expect(live.refresh(node(root, "b"), deep: false).isEmpty)
    #expect(live.refresh(node(root, "a/deep"), deep: false).isEmpty)
    #expect(live.refresh(root, deep: true).isEmpty)
    #expect(root.totals == before)
    expectMatchesFreshScan(root, keep: keep)
}

/// One link inside the refreshed folder, one outside: the outside file's link count drops.
@Test(arguments: [Int64(0), 100_000_000])
func hardLinkSplitAcrossRefreshedFolder(keep: Int64) throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = scan(path, keep: keep)
    let live = LiveTree(root: root, keepFilesAbove: keep)
    let unit = Int64(2_000_000 + 4096 - 1) / 4096 * 4096
    // The inode's credit sits at the root, the lowest common ancestor of a and b.
    #expect(node(root, "b").reclaimableSize == 0)

    try FileManager.default.removeItem(atPath: path + "/a/hardlink")
    let followUps = live.refresh(node(root, "a"), deep: true)
    #expect(followUps.map(\.name) == ["b"])
    // Until b is re-read its file still claims two links: a lower bound, never more.
    #expect(node(root, "b").reclaimableSize == 0)
    settle(live, followUps)
    #expect(node(root, "b").reclaimableSize >= unit)
    expectMatchesFreshScan(root, keep: keep)

    // A new link inside the folder to b/hard, which b now counts as unshared. b had no change
    // of its own; the refresh finds b/hard by file id and re-reads b. A folded file has no id.
    #expect(link(path + "/b/hard", path + "/a/deep/again") == 0)
    settle(live, live.refresh(node(root, "a/deep"), deep: false))
    if keep == 0 {
        #expect(node(root, "b").reclaimableSize == 0)
        #expect(!live.needsRescan)
        expectMatchesFreshScan(root, keep: keep)
    } else {
        #expect(live.needsRescan)
    }
}

/// A new clone, in a refreshed folder, of a file elsewhere that was unshared until now.
@Test func newCloneOfUnsharedFileElsewhereIsFound() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = scan(path, keep: 0)
    let live = LiveTree(root: root, keepFilesAbove: 0)
    #expect(clonefile(path + "/a/plain", path + "/b/plain-copy", 0) == 0)
    settle(live, live.refresh(node(root, "b"), deep: false))
    #expect(!live.needsRescan)
    expectMatchesFreshScan(root, keep: 0)
}

/// A clone group split between a refreshed folder and its sibling.
@Test(arguments: [Int64(0), 100_000_000])
func cloneGroupSplitAcrossSiblings(keep: Int64) throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = scan(path, keep: keep)
    let live = LiveTree(root: root, keepFilesAbove: keep)
    let aBefore = node(root, "a").reclaimableSize

    // With b/clone gone, every remaining member is inside a: a gains the shared blocks.
    try FileManager.default.removeItem(atPath: path + "/b/clone")
    let followUps = live.refresh(node(root, "b"), deep: false)
    #expect(!followUps.isEmpty)
    settle(live, followUps)
    #expect(node(root, "a").reclaimableSize > aBefore)
    expectMatchesFreshScan(root, keep: keep)

    // Cloning into b again splits the group across the siblings once more.
    #expect(clonefile(path + "/a/orig", path + "/b/clone2", 0) == 0)
    settle(live, live.refresh(node(root, "b"), deep: false))
    #expect(node(root, "a").reclaimableSize == aBefore)
    expectMatchesFreshScan(root, keep: keep)
}

@Test func shallowRefreshAddsAndRemovesFolders() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = scan(path, keep: 0)
    let live = LiveTree(root: root, keepFilesAbove: 0)
    let a = node(root, "a")
    try FileManager.default.createDirectory(atPath: path + "/a/new/inner", withIntermediateDirectories: true)
    try Data(count: 3_000_000).write(to: URL(fileURLWithPath: path + "/a/new/inner/f"))
    try FileManager.default.removeItem(atPath: path + "/a/deep")
    settle(live, live.refresh(a, deep: false))
    #expect(node(root, "a") === a)
    #expect(a.dirs.map(\.name) == ["new"])
    expectMatchesFreshScan(root, keep: 0)

    // A refreshed folder that is gone leaves the tree.
    try FileManager.default.removeItem(atPath: path + "/a")
    settle(live, live.refresh(a, deep: false))
    #expect(!root.dirs.contains { $0.name == "a" })
    expectMatchesFreshScan(root, keep: 0)
}

@Test func planCoalescesBurstsIntoFewRefreshes() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    for i in 0..<300 {
        try FileManager.default.createDirectory(atPath: "\(path)/b/nm/p\(i)/lib", withIntermediateDirectories: true)
    }
    let root = scan(path, keep: 0)
    let live = LiveTree(root: root, keepFilesAbove: 0)

    let base = root.name  // realpath: /private/var/…, as FSEvents reports it
    // Unknown folders map to their nearest known ancestor; duplicates collapse.
    guard case .refresh(let one) = live.plan([.init(path: base + "/a/x/y", deep: false), .init(path: base + "/a", deep: false)])
    else { Issue.record("expected refresh"); return }
    #expect(one.count == 1 && one[0].node.name == "a" && !one[0].deep)

    // A deep refresh covers changes below it.
    guard case .refresh(let covered) = live.plan([.init(path: base + "/a", deep: true), .init(path: base + "/a/deep", deep: false)])
    else { Issue.record("expected refresh"); return }
    #expect(covered.count == 1 && covered[0].deep)

    // 600 changed folders under b/nm become one deep refresh of b/nm.
    let burst = (0..<300).flatMap { i in
        [LiveTree.Change(path: "\(base)/b/nm/p\(i)", deep: false), .init(path: "\(base)/b/nm/p\(i)/lib", deep: false)]
    }
    guard case .refresh(let few) = live.plan(burst) else { Issue.record("expected refresh"); return }
    #expect(few.count == 1 && few[0].node.name == "nm" && few[0].deep)

    if case .refresh = live.plan([.init(path: base, deep: true)]) { Issue.record("root MustScanSubDirs must rescan") }
}

/// Past the member limit clone paths are only counted; the totals stay those of a full listing.
@Test func cloneMemberLimitKeepsTotalsButStopsBranchRefresh() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let listed = DiskScanner(rootPath: path, keepFilesAbove: 0)
    let full = listed.run()
    Aggregator.compute(full)
    let capped = DiskScanner(rootPath: path, keepFilesAbove: 0, memberLimit: 0)
    let counted = capped.run()
    Aggregator.compute(counted)
    #expect(listed.canRefreshBranches)
    #expect(!capped.canRefreshBranches)
    var stack: [(DirNode, DirNode)] = [(full, counted)]
    while let (a, b) = stack.popLast() {
        #expect(a.totals == b.totals, "\(a.path)")
        #expect(a.cloneSharedSize == b.cloneSharedSize, "\(a.path)")
        for c in a.dirs { stack.append((c, b.dirs.first { $0.name == c.name }!)) }
    }
}
