import Foundation
import Testing
@testable import SweepCore

/// Drives a scanned tree from FSEvents the way the app does: plan each batch, refresh, follow up.
private final class LiveHarness: @unchecked Sendable {
    let live: LiveTree
    var watcher: FileWatcher!
    let lock = NSLock()
    var refreshes = 0
    var rescans = 0
    var batches = 0
    var appliedAt: [Date] = []

    init(path: String) {
        let root = DiskScanner(rootPath: path, keepFilesAbove: 0).run()
        Aggregator.compute(root)
        live = LiveTree(root: root, keepFilesAbove: 0)
        watcher = FileWatcher(root: root.name, ignoreSelf: false) { [unowned self] batch in self.apply(batch) }
    }

    func apply(_ batch: FileWatcher.Batch) {
        lock.lock(); defer { lock.unlock() }
        batches += 1
        guard case .changes(let changes) = batch, case .refresh(let targets) = live.plan(changes) else {
            rescans += 1
            return
        }
        var queue = targets
        while !queue.isEmpty {
            refreshes += queue.count
            queue = queue.flatMap { live.refresh($0.node, deep: $0.deep).map { ($0, false) } }
        }
        appliedAt.append(Date())
    }

    func waitUntil(timeout: Double = 15, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            lock.lock(); let ok = condition(); lock.unlock()
            if ok { return true }
            usleep(20_000)
        }
        return false
    }
}

@Test func watcherCoalescesBurstsAndShowsDeletesQuickly() throws {
    let path = NSTemporaryDirectory() + "truesweep-watch-\(UUID().uuidString)"
    let fm = FileManager.default
    try fm.createDirectory(atPath: path + "/project/src", withIntermediateDirectories: true)
    try Data(count: 2_000_000).write(to: URL(fileURLWithPath: path + "/project/src/big"))
    defer { try? fm.removeItem(atPath: path) }
    let h = LiveHarness(path: path)
    #expect(h.watcher.start())
    defer { h.watcher.stop() }
    usleep(300_000)

    // Burst: an install writing 200 packages × 25 files.
    let nm = path + "/project/node_modules"
    for p in 0..<200 {
        let dir = "\(nm)/pkg\(p)/lib"
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for f in 0..<25 { fm.createFile(atPath: "\(dir)/f\(f).js", contents: Data(count: 2048)) }
    }
    #expect(h.waitUntil { h.live.root.reportedSize >= 200 * 25 * 2048 + 2_000_000 && h.batches > 0 })
    usleep(1_500_000)
    let burst = h.watcher.stats
    print("burst: \(burst.events) events -> \(burst.batches) batches, \(h.refreshes) folder refreshes, \(h.rescans) rescans")
    #expect(h.refreshes < 50)

    // Delete: rm -rf node_modules; time until the tree no longer holds it.
    let before = h.watcher.stats
    let started = Date()
    try fm.removeItem(atPath: nm)
    let project = h.live.root.dirs.first { $0.name == "project" }!
    #expect(project.dirs.contains { $0.name == "node_modules" })
    #expect(h.waitUntil { !project.dirs.contains { $0.name == "node_modules" } })
    let latency = Date().timeIntervalSince(started)
    usleep(1_000_000)
    let after = h.watcher.stats
    print(String(format: "delete: shown after %.2f s; %d events -> %d batches", latency,
                 after.events - before.events, after.batches - before.batches))
    #expect(latency < 2)
    #expect(h.live.root.reportedSize < 2_100_000)
}
