import Foundation
import Testing
@testable import SweepCore

/// Builds real files on APFS so the kernel reports genuine clone and link attributes.
private func fixture() throws -> String {
    let root = NSTemporaryDirectory() + "truesweep-\(UUID().uuidString)"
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
    #expect(symlink(root + "/a/plain", root + "/b/sym") == 0)
    return root
}

private func dir(_ root: DirNode, _ path: String) -> DirNode {
    var d = root
    for part in path.split(separator: "/") { d = d.dirs.first { $0.name == part }! }
    return d
}

@Test func countsSharedDataOnceAndOnlyWhereFullyContained() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = DiskScanner(rootPath: path, keepFilesAbove: 0).run()
    Aggregator.compute(root)

    let unit = dir(root, "a").files.first { $0.name == "plain" }!.allocSize
    // 3 clone paths + 2 hard-link paths + plain + symlink.
    #expect(root.reportedSize >= 6 * unit)
    // Unique data: clone group, hard-linked inode, plain file.
    #expect(root.reclaimableSize == 3 * unit)

    let a = dir(root, "a")
    // a holds plain fully; the clone group and hard link escape into b.
    #expect(a.reclaimableSize == unit)
    #expect(dir(root, "a/deep").reclaimableSize == 0)
    #expect(dir(root, "b").reclaimableSize == 0)

    let hard = dir(root, "b").files.first { $0.name == "hard" }!
    #expect(hard.isHardLinked && hard.reclaimable == 0 && hard.linksOutsideScan == 0)
}

@Test func hardLinkOutsideScanIsNeverReclaimable() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = DiskScanner(rootPath: path + "/a", keepFilesAbove: 0).run()
    Aggregator.compute(root)
    let hl = root.files.first { $0.name == "hardlink" }!
    #expect(hl.linksOutsideScan == 1)
    #expect(root.reclaimableSize == root.files.first { $0.name == "plain" }!.allocSize)
}

@Test func lcaHandlesSiblingsAndAncestors() {
    let r = DirNode(name: "/", parent: nil)
    let a = DirNode(name: "a", parent: r), b = DirNode(name: "b", parent: r)
    let a1 = DirNode(name: "1", parent: a)
    #expect(Aggregator.lowestCommonAncestor(a1, b) === r)
    #expect(Aggregator.lowestCommonAncestor(a1, a) === a)
}

@Test func foldingSmallFilesKeepsTotals() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let full = DiskScanner(rootPath: path, keepFilesAbove: 0).run()
    let folded = DiskScanner(rootPath: path, keepFilesAbove: 100_000_000).run()
    Aggregator.compute(full)
    Aggregator.compute(folded)
    #expect(folded.files.isEmpty && dir(folded, "a").files.isEmpty)
    #expect(full.reportedSize == folded.reportedSize)
    #expect(full.reclaimableSize == folded.reclaimableSize)
    #expect(dir(full, "a").reclaimableSize == dir(folded, "a").reclaimableSize)
    #expect(dir(full, "b").reclaimableSize == dir(folded, "b").reclaimableSize)
}

@Test func removingSeveralItemsRetotalsOnce() throws {
    let path = try fixture()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let root = DiskScanner(rootPath: path, keepFilesAbove: 0).run()
    Aggregator.compute(root)
    let a = dir(root, "a")
    let plain = a.files.first { $0.name == "plain" }!
    let orig = a.files.first { $0.name == "orig" }!
    Aggregator.remove([.file(plain, parent: a), .file(orig, parent: a), .dir(dir(root, "a/deep"))], root: root)
    #expect(a.files.map(\.name) == ["hardlink"])
    #expect(a.dirs.isEmpty)
    #expect(root.reportedSize == 3 * plain.allocSize)  // b/hard, a/hardlink, b/clone
    #expect(a.reclaimableSize == 0)
}

/// Regression: cancelling while workers were mid-read made them publish into lanes `cancel()` had emptied.
@Test func cancellingMidScanDoesNotCrash() throws {
    let root = NSTemporaryDirectory() + "truesweep-cancel-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: root) }
    for a in 0..<8 {
        for b in 0..<40 {
            try FileManager.default.createDirectory(atPath: "\(root)/\(a)/\(b)/x/y", withIntermediateDirectories: true)
        }
    }
    for i in 0..<40 {
        let scanner = DiskScanner(rootPath: root, threads: 6)
        let done = DispatchSemaphore(value: 0)
        Thread { scanner.run(); done.signal() }.start()
        usleep(UInt32(i % 8) * 200)
        scanner.cancel()
        done.wait()
    }
}
