import Foundation
import Testing
@testable import SweepCore

/// Two-level hub: snapshot link → repo blob link → shared `hub/blobs/xx/<sha>` with a `.refs` sidecar.
private func fakeHub() throws -> String {
    let hub = NSTemporaryDirectory() + "hf-\(UUID().uuidString)"
    let fm = FileManager.default
    try fm.createDirectory(atPath: hub + "/blobs/aa", withIntermediateDirectories: true)
    func blob(_ sha: String, _ bytes: Int, refs: [String]) throws {
        try Data(count: bytes).write(to: URL(fileURLWithPath: hub + "/blobs/aa/" + sha))
        try (refs.joined(separator: "\n") + "\n").write(toFile: hub + "/blobs/aa/" + sha + ".refs", atomically: true, encoding: .utf8)
    }
    func repo(_ name: String, files: [(String, String)]) throws {
        let snap = hub + "/\(name)/snapshots/c0ffee"
        try fm.createDirectory(atPath: snap, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: hub + "/\(name)/blobs", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: hub + "/\(name)/refs", withIntermediateDirectories: true)
        try "c0ffee".write(toFile: hub + "/\(name)/refs/main", atomically: true, encoding: .utf8)
        for (file, sha) in files {
            try fm.createSymbolicLink(atPath: hub + "/\(name)/blobs/\(sha)", withDestinationPath: "../../blobs/aa/\(sha)")
            try fm.createSymbolicLink(atPath: snap + "/" + file, withDestinationPath: "../../blobs/\(sha)")
        }
    }
    try blob("own1", 100_000, refs: ["models--o--a/blobs/own1"])
    try blob("shared", 200_000, refs: ["models--o--a/blobs/shared", "models--o--b/blobs/shared"])
    try blob("own2", 300_000, refs: ["models--o--b/blobs/own2"])
    try repo("models--o--a", files: [("w.bin", "own1"), ("tok.json", "shared")])
    try repo("models--o--b", files: [("w.bin", "own2"), ("tok.json", "shared")])
    return hub
}

@Test func resolvesTwoLevelLinksToSharedStore() throws {
    let hub = try fakeHub()
    defer { try? FileManager.default.removeItem(atPath: hub) }
    let index = HFCacheIndex(hubPath: hub)
    #expect(index.repos.map(\.id) == ["o/a", "o/b"])
    let shared = index.blobs.values.first { $0.path.hasSuffix("/shared") }!
    #expect(Set(shared.owners.map(\.repo)) == ["models--o--a", "models--o--b"])
    #expect(shared.owners.allSatisfy { $0.repoLink != nil })
}

@Test func singleRepoKeepsSharedBlobButJointDeleteFreesIt() throws {
    let hub = try fakeHub()
    defer { try? FileManager.default.removeItem(atPath: hub) }
    let index = HFCacheIndex(hubPath: hub)
    let a = index.repos[0], b = index.repos[1]

    let solo = index.plan(for: a)
    #expect(solo.extraDeletes.contains { $0.hasSuffix("/own1") })
    #expect(!solo.extraDeletes.contains { $0.hasSuffix("/shared") })
    #expect(solo.refsCleanup.keys.contains { $0.hasSuffix("/shared.refs") })

    let joint = index.plan(for: [a, b])
    #expect(joint.extraDeletes.contains { $0.hasSuffix("/shared") })
    #expect(joint.extraDeletes.contains { $0.hasSuffix("/shared.refs") })
    #expect(joint.refsCleanup.isEmpty)
    #expect(joint.freed > solo.freed + index.plan(for: b).freed)
}

@Test func refsCleanupDropsOnlyDeletedRepoLines() throws {
    let hub = try fakeHub()
    defer { try? FileManager.default.removeItem(atPath: hub) }
    let index = HFCacheIndex(hubPath: hub)
    HFCacheIndex.applyRefsCleanup(index.plan(for: index.repos[0]).refsCleanup)
    let refs = try String(contentsOfFile: hub + "/blobs/aa/shared.refs", encoding: .utf8)
    #expect(refs == "models--o--b/blobs/shared\n")
}
