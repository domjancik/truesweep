import Foundation
import SweepCore

// tsweep [path] [--depth N] [--top N] [--sort real|reported|shared]
var path = FileManager.default.currentDirectoryPath
var depth = 1
var top = 25
var sort = SortKey.reclaimable
var threads = 6
var keepAbove: Int64 = 1_000_000
var hfMode = false
var pkgMode = false
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--depth": depth = Int(it.next() ?? "") ?? depth
    case "--top": top = Int(it.next() ?? "") ?? top
    case "--threads": threads = Int(it.next() ?? "") ?? threads
    case "--all-files": keepAbove = 0
    case "--hf": hfMode = true
    case "--pkg": pkgMode = true
    case "--caches":
        for c in KnownCaches.find() { print(c.label.padding(toLength: 18, withPad: " ", startingAt: 0), c.path) }
        exit(0)
    case "--sort":
        switch it.next() {
        case "reported": sort = .reported
        case "shared": sort = .shared
        default: sort = .reclaimable
        }
    case "-h", "--help":
        print("usage: tsweep [path] [--depth N] [--top N] [--sort real|reported|shared] [--threads N] [--all-files] [--hf] [--pkg] [--caches]")
        exit(0)
    default: path = a
    }
}

if hfMode {
    let hf = HFCacheIndex(hubPath: path)
    func pad(_ s: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - s.count)) + s }
    print(pad("USED", 10) + pad("FREED", 11) + "  REPO / REVISION")
    for repo in hf.repos.sorted(by: { hf.plan(for: $0).used > hf.plan(for: $1).used }) {
        let p = hf.plan(for: repo)
        let shared = p.used - p.freed
        print(pad(ByteFormat.string(p.used), 10) + pad(ByteFormat.string(p.freed), 11) + "  \(repo.kind) \(repo.id)"
              + (shared > 0 ? "  (shares \(ByteFormat.string(shared)) with other repos)" : "")
              + (repo.revisions.isEmpty ? "  (no snapshots: refs only)" : ""))
        if repo.revisions.count > 1 {
            for rev in repo.revisions {
                let rp = hf.plan(for: rev, in: repo)
                print(pad(ByteFormat.string(rp.used), 10) + pad(ByteFormat.string(rp.freed), 11)
                      + "    @\(rev.commit.prefix(8)) " + (rev.refs.isEmpty ? "(detached)" : "(\(rev.refs.joined(separator: ", ")))"))
            }
        }
    }
    let orphans = hf.orphans()
    let orphanBytes = orphans.reduce(0) { $0 + $1.size }
    print("\n\(hf.blobs.count) blobs, \(orphans.count) orphaned (\(ByteFormat.string(orphanBytes)))")
    for b in orphans.sorted(by: { $0.size > $1.size }).prefix(10) {
        print(pad(ByteFormat.string(b.size), 10) + "  " + (b.isPartial ? "partial " : "") + b.path)
    }
    exit(0)
}

if pkgMode {
    func pad(_ s: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - s.count)) + s }
    let tree = DiskScanner(rootPath: path).run()
    Aggregator.compute(tree)
    let kind = PackageCacheIndex.detect(path: tree.path, childNames: tree.dirs.map(\.name))
    guard let kind else { print("not a bun, npm or uv cache: \(tree.path)"); exit(1) }
    let t0 = Date()
    // Reuse the app's saved lockfile list when present.
    let saved = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TrueSweep/lockfiles.txt")
    let found: (found: [String], binary: [String])
    if let text = try? String(contentsOf: saved, encoding: .utf8) {
        found = (text.split(separator: "\n").map(String.init).filter { FileManager.default.fileExists(atPath: $0) }, [])
    } else {
        found = LockfileIndex.discover(roots: [NSHomeDirectory()], qos: .userInitiated)
    }
    let locks = LockfileIndex(lockfiles: found.found, binary: found.binary)
    let cache = PackageCacheIndex(kind: kind, path: tree.path)
    print(String(format: "%@: %d entries · %d lockfiles (%d binary bun.lockb skipped), %d pinned versions · %.1fs",
                 kind.rawValue, cache.entries.count, found.found.count, found.binary.count, locks.packageCount,
                 Date().timeIntervalSince(t0)))
    var totals: [String: (n: Int, reported: Int64, real: Int64)] = [:]
    for e in cache.entries {
        var reported = e.size ?? 0, real = e.size ?? 0
        if e.size == nil, let item = tree.item(atPath: e.path) { reported = item.reported; real = item.reclaimable }
        let label: String
        switch e.status(in: locks) {
        case .needed: label = "needed (pinned by a lockfile)"
        case .superseded: label = "superseded (other version pinned)"
        case .unreferenced: label = "unreferenced (no lockfile mentions it)"
        case .regenerable: label = "regenerable metadata/builds"
        case .unknown: label = "unknown package folder"
        }
        let t = totals[label] ?? (0, 0, 0)
        totals[label] = (t.n + 1, t.reported + reported, t.real + real)
    }
    print(pad("REPORTED", 10) + pad("REAL", 11) + pad("COUNT", 8) + "  STATUS")
    for (label, t) in totals.sorted(by: { $0.value.real > $1.value.real }) {
        print(pad(ByteFormat.string(t.reported), 10) + pad(ByteFormat.string(t.real), 11) + pad("\(t.n)", 8) + "  " + label)
    }
    exit(0)
}

let scanner = DiskScanner(rootPath: path, threads: threads, keepFilesAbove: keepAbove)
let started = Date()
if ProcessInfo.processInfo.environment["TSWEEP_PROGRESS"] != nil {
    Thread.detachNewThread {
        while true {
            sleep(2)
            let s = scanner.snapshot()
            if s.finished { return }
            FileHandle.standardError.write("\(s.dirs) dirs \(s.files) files \(s.currentPath)\n".data(using: .utf8)!)
        }
    }
}
let root = scanner.run()
Aggregator.compute(root)
let p = scanner.snapshot()
let elapsed = Date().timeIntervalSince(started)

func pad(_ s: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - s.count)) + s }

func row(_ reported: Int64, _ real: Int64, _ label: String) -> String {
    pad(ByteFormat.string(reported), 10) + pad(ByteFormat.string(real), 11) + pad(ByteFormat.string(reported - real), 11) + "  " + label
}

print(pad("REPORTED", 10) + pad("REAL", 11) + pad("SHARED", 11) + "  PATH")
print(row(root.reportedSize, root.reclaimableSize, root.path))

func walk(_ d: DirNode, level: Int) {
    guard level <= depth else { return }
    for item in d.items(sortedBy: sort).prefix(top) {
        let indent = String(repeating: "  ", count: level)
        switch item {
        case .dir(let c):
            let tag = c.cleanupHint.map { " [\($0)]" } ?? ""
            print(row(c.reportedSize, c.reclaimableSize, indent + c.name + "/" + tag))
            walk(c, level: level + 1)
        case .file(let f, _):
            var note = ""
            if f.linksOutsideScan > 0 { note = " (hard link, \(f.linksOutsideScan) outside)" }
            else if f.isHardLinked { note = " (hard link x\(f.linkCount))" }
            else if f.mayShareBlocks && f.sharedBytes > 0 { note = " (clone)" }
            print(row(f.allocSize, f.reclaimable, indent + f.name + note))
        case .smallFiles:
            print(row(item.reported, item.reclaimable, indent + "<" + item.name + ">"))
        }
    }
}
walk(root, level: 1)

FileHandle.standardError.write(String(
    format: "\n%d files, %d dirs, %d unreadable, %.2fs. hard-link shared %@, clone/snapshot shared %@\n",
    p.files, p.dirs, p.errors, elapsed,
    ByteFormat.string(root.hardLinkSharedSize), ByteFormat.string(root.cloneSharedSize)).data(using: .utf8)!)
