import Darwin
import Foundation

/// Reads a Hugging Face hub cache so its content-addressed blobs can be shown by model.
///
/// Layout: `<repo>/snapshots/<commit>/<file>` is a symlink into `<repo>/blobs/<sha>`, which is
/// either the data itself (standard layout) or another symlink into a shared, deduplicated
/// `<hub>/blobs/<xx>/<sha>` store with a `<sha>.refs` sidecar listing the repo links that use it.
/// Ownership comes from resolving every snapshot link, so either layout works.
public final class HFCacheIndex: @unchecked Sendable {
    public struct Owner: Hashable, Sendable {
        /// Repo folder name, e.g. `models--Qwen--Qwen3.5-9B`.
        public let repo: String
        public let commit: String
        /// File path inside the snapshot, e.g. `model-00001-of-00004.safetensors`.
        public let file: String
        /// The snapshot symlink itself.
        public let snapshotPath: String
        /// Repo-level `blobs/<sha>` link, when it points on into the shared store.
        public let repoLink: String?
    }

    public struct Blob: Sendable {
        public let path: String
        public let size: Int64
        public let refsFile: String?
        public let isPartial: Bool
        public var owners: [Owner] = []
    }

    public struct Revision: Sendable {
        public let commit: String
        public let path: String
        public let refs: [String]
        public let fileCount: Int
    }

    public struct Repo: Sendable {
        public let dirName: String
        public let path: String
        /// model, dataset or space.
        public let kind: String
        /// `org/name`.
        public let id: String
        public let revisions: [Revision]
    }

    public let hubPath: String
    public private(set) var repos: [Repo] = []
    /// Keyed by the blob's real path.
    public private(set) var blobs: [String: Blob] = [:]

    private static let prefixes = ["models--", "datasets--", "spaces--"]

    /// True when `path` holds repo folders in hub-cache naming.
    public static func isHub(_ path: String) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return names.contains { name in prefixes.contains { name.hasPrefix($0) } }
            && names.contains { FileManager.default.fileExists(atPath: path + "/" + $0 + "/snapshots") }
    }

    public init(hubPath: String) {
        self.hubPath = Self.realPath(hubPath) ?? hubPath
        load()
    }

    private static func realPath(_ p: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(p, &buf) != nil ? String(cString: buf) : nil
    }

    private static func fileType(_ p: String) -> mode_t? {
        var st = stat()
        return lstat(p, &st) == 0 ? st.st_mode & S_IFMT : nil
    }

    private func addBlobs(in dir: String) {
        guard let e = FileManager.default.enumerator(atPath: dir) else { return }
        while let rel = e.nextObject() as? String {
            let p = dir + "/" + rel
            var st = stat()
            let leaf = (rel as NSString).lastPathComponent
            // Sidecars, lock files and store markers are bookkeeping, not content.
            guard !leaf.hasSuffix(".refs"), !leaf.hasSuffix(".lock"), !leaf.hasPrefix("."),
                  lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            let refs = p + ".refs"
            blobs[p] = Blob(
                path: p, size: Int64(st.st_blocks) * 512,
                refsFile: FileManager.default.fileExists(atPath: refs) ? refs : nil,
                isPartial: rel.hasSuffix(".incomplete"))
        }
    }

    private func load() {
        let fm = FileManager.default
        addBlobs(in: hubPath + "/blobs")
        let names = ((try? fm.contentsOfDirectory(atPath: hubPath)) ?? []).sorted()
        for name in names {
            guard let prefix = Self.prefixes.first(where: { name.hasPrefix($0) }) else { continue }
            let repoPath = hubPath + "/" + name
            addBlobs(in: repoPath + "/blobs")

            var refs: [String: String] = [:]
            if let e = fm.enumerator(atPath: repoPath + "/refs") {
                while let rel = e.nextObject() as? String {
                    if let commit = try? String(contentsOfFile: repoPath + "/refs/" + rel, encoding: .utf8) {
                        refs[rel] = commit.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }

            var revisions: [Revision] = []
            let snapshots = repoPath + "/snapshots"
            for commit in ((try? fm.contentsOfDirectory(atPath: snapshots)) ?? []).sorted() {
                let revPath = snapshots + "/" + commit
                var count = 0
                if let e = fm.enumerator(atPath: revPath) {
                    while let rel = e.nextObject() as? String {
                        let p = revPath + "/" + rel
                        guard let type = Self.fileType(p), type != S_IFDIR else { continue }
                        count += 1
                        attach(Owner(repo: name, commit: commit, file: rel, snapshotPath: p, repoLink: repoLink(of: p)),
                               at: p, isLink: type == S_IFLNK)
                    }
                }
                revisions.append(Revision(
                    commit: commit, path: revPath,
                    refs: refs.filter { $0.value == commit }.map(\.key).sorted(), fileCount: count))
            }

            repos.append(Repo(
                dirName: name, path: repoPath, kind: String(prefix.dropLast(3)),
                id: name.dropFirst(prefix.count).replacingOccurrences(of: "--", with: "/"),
                revisions: revisions))
        }
    }

    /// The snapshot link's direct target, when that target is itself a link (shared-store layout).
    private func repoLink(of snapshotFile: String) -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: snapshotFile) else { return nil }
        let abs = target.hasPrefix("/") ? target
            : ((snapshotFile as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
        let normalized = Self.lexicallyNormalized(abs)
        return Self.fileType(normalized) == S_IFLNK ? normalized : nil
    }

    /// Resolves `.` and `..` textually. `standardizingPath` would follow the final symlink,
    /// which skips exactly the repo-level link this needs to see.
    static func lexicallyNormalized(_ path: String) -> String {
        var parts: [Substring] = []
        for c in path.split(separator: "/") {
            if c == "." { continue }
            if c == ".." { _ = parts.popLast(); continue }
            parts.append(c)
        }
        return "/" + parts.joined(separator: "/")
    }

    private func attach(_ owner: Owner, at path: String, isLink: Bool) {
        guard let real = isLink ? Self.realPath(path) : path else { return }
        if blobs[real] == nil {
            // A plain file inside the snapshot (no-symlink fallback) is its own blob.
            var st = stat()
            guard lstat(real, &st) == 0 else { return }
            blobs[real] = Blob(path: real, size: Int64(st.st_blocks) * 512, refsFile: nil, isPartial: false)
        }
        blobs[real]!.owners.append(owner)
    }

    // MARK: - Derived views

    public func blobs(usedBy repo: Repo) -> [Blob] {
        blobs.values.filter { $0.owners.contains { $0.repo == repo.dirName } }
    }

    public func orphans() -> [Blob] {
        blobs.values.filter { $0.owners.isEmpty }
    }

    public func displayName(repoDir: String) -> String {
        repos.first { $0.dirName == repoDir }?.id ?? repoDir
    }

    /// What deleting a repo folder really involves.
    public struct Plan: Sendable {
        /// Bytes freed: blobs no other repo (or revision) uses, plus orphans stored inside the folder.
        public var freed: Int64 = 0
        /// Unique blob bytes the item uses.
        public var used: Int64 = 0
        /// Files outside the item's folder to delete with it.
        public var extraDeletes: [String] = []
        /// `.refs` sidecars of blobs that stay, with the line prefix to drop from each.
        public var refsCleanup: [String: String] = [:]
    }

    public func plan(for repo: Repo) -> Plan {
        plan(for: [repo])
    }

    /// Deleting several repos together also frees blobs that only those repos share.
    public func plan(for repos: [Repo]) -> Plan {
        var p = Plan()
        let names = Set(repos.map(\.dirName))
        for b in blobs.values {
            let inside = repos.contains { b.path.hasPrefix($0.path + "/") }
            let users = Set(b.owners.map(\.repo))
            guard !users.isDisjoint(with: names) || inside else { continue }
            if !users.isDisjoint(with: names) { p.used += b.size }
            if users.isSubset(of: names) {
                p.freed += b.size
                if !inside {
                    p.extraDeletes.append(b.path)
                    if let r = b.refsFile { p.extraDeletes.append(r) }
                }
            } else if let r = b.refsFile {
                p.refsCleanup[r] = users.intersection(names).sorted().map { $0 + "/" }.joined(separator: "\n")
            }
        }
        p.extraDeletes.sort()
        return p
    }

    public func repo(atPath path: String) -> Repo? {
        repos.first { $0.path == path }
    }

    public func plan(for rev: Revision, in repo: Repo) -> Plan {
        var p = Plan()
        let mine = { (o: Owner) in o.repo == repo.dirName && o.commit == rev.commit }
        for b in blobs.values where b.owners.contains(where: mine) {
            p.used += b.size
            guard b.owners.allSatisfy(mine) else { continue }
            p.freed += b.size
            if !b.path.hasPrefix(rev.path + "/") {
                p.extraDeletes.append(b.path)
                if let r = b.refsFile { p.extraDeletes.append(r) }
            }
            for link in Set(b.owners.compactMap(\.repoLink)) { p.extraDeletes.append(link) }
        }
        p.extraDeletes.sort()
        return p
    }

    /// Drops lines naming deleted repo links from `.refs` sidecars of blobs that stay.
    /// Each value holds one or more newline-separated line prefixes.
    public static func applyRefsCleanup(_ cleanup: [String: String]) {
        for (file, prefixList) in cleanup {
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            let prefixes = prefixList.split(separator: "\n").map(String.init)
            let kept = text.split(separator: "\n", omittingEmptySubsequences: true)
                .filter { line in !prefixes.contains { line.hasPrefix($0) } }
            try? (kept.joined(separator: "\n") + (kept.isEmpty ? "" : "\n")).write(toFile: file, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Labels for the browser

    public typealias Annotation = PathAnnotation

    /// Annotations keyed by absolute path.
    public func annotations() -> [String: Annotation] {
        var out: [String: Annotation] = [:]
        let orphanBytes = orphans().reduce(0) { $0 + $1.size }
        out[hubPath] = Annotation(
            title: (hubPath as NSString).lastPathComponent,
            subtitle: "Hugging Face cache · \(repos.count) repos · \(blobs.count) blobs")
        // Its bytes are already shown under the models that use them; deleting it breaks them all.
        out[hubPath + "/blobs"] = Annotation(
            title: "blobs",
            subtitle: "shared store of the models listed here · delete models, not this"
                + (orphanBytes > 0 ? " · \(ByteFormat.string(orphanBytes)) unused" : ""),
            real: orphanBytes, warning: true)

        func label(_ b: Blob) -> (String, String, Bool) {
            guard let first = b.owners.first else {
                return (b.isPartial ? "partial download" : "unused blob", "no snapshot links to it", false)
            }
            let repoIDs = Array(Set(b.owners.map { displayName(repoDir: $0.repo) })).sorted()
            let more = repoIDs.count > 1 ? " +\(repoIDs.count - 1) more" : ""
            return ((first.file as NSString).lastPathComponent,
                    "\(repoIDs[0])\(more) · deleting only this breaks the model", true)
        }

        var storeDirs: [String: Set<String>] = [:]
        for b in blobs.values {
            let (title, subtitle, used) = label(b)
            out[b.path] = Annotation(title: title, subtitle: subtitle, warning: used)
            let parent = (b.path as NSString).deletingLastPathComponent
            if parent != hubPath + "/blobs", parent.hasPrefix(hubPath + "/blobs") {
                storeDirs[parent, default: []].formUnion(b.owners.map { displayName(repoDir: $0.repo) })
            }
            for o in b.owners {
                out[o.snapshotPath] = Annotation(
                    title: (o.file as NSString).lastPathComponent, subtitle: "link to a \(ByteFormat.string(b.size)) blob",
                    reported: b.size, real: 0)
                if let link = o.repoLink {
                    out[link] = Annotation(title: (o.file as NSString).lastPathComponent, subtitle: "link into the shared store",
                                           reported: b.size, real: 0)
                }
            }
        }
        for (dir, owners) in storeDirs {
            let names = owners.sorted()
            out[dir] = Annotation(
                title: (dir as NSString).lastPathComponent,
                subtitle: names.isEmpty ? "unused blobs" : names.prefix(2).joined(separator: ", ") + (names.count > 2 ? " +\(names.count - 2)" : ""))
        }

        for repo in repos {
            let p = plan(for: repo)
            let shared = p.used - p.freed
            let mainRef = repo.revisions.first { $0.refs.contains("main") }.map { "main @\($0.commit.prefix(7))" }
            var bits = [repo.kind]
            if let mainRef { bits.append(mainRef) }
            if repo.revisions.count > 1 { bits.append("\(repo.revisions.count) revisions") }
            if repo.revisions.isEmpty { bits.append("empty: refs only, no files downloaded") }
            if shared > 0 { bits.append("\(ByteFormat.string(shared)) shared with other repos") }
            if !p.extraDeletes.isEmpty { bits.append("delete also removes its blobs") }
            out[repo.path] = Annotation(
                title: repo.id, subtitle: bits.joined(separator: " · "),
                reported: p.used, real: p.freed, extraDeletes: p.extraDeletes, refsCleanup: p.refsCleanup)
            out[repo.path + "/snapshots"] = Annotation(
                title: "snapshots", subtitle: "\(repo.revisions.count) revision(s) of \(repo.id)",
                reported: p.used, real: 0)
            for rev in repo.revisions {
                let rp = plan(for: rev, in: repo)
                let refs = rev.refs.isEmpty ? "detached: no branch or tag points here" : rev.refs.joined(separator: ", ")
                out[rev.path] = Annotation(
                    title: "\(rev.commit.prefix(8)) (\(rev.refs.first ?? "detached"))",
                    subtitle: "\(rev.fileCount) files · \(refs)"
                        + (rp.used > rp.freed ? " · \(ByteFormat.string(rp.used - rp.freed)) shared with other revisions or repos" : ""),
                    reported: rp.used, real: rp.freed, extraDeletes: rp.extraDeletes)
            }
        }
        return out
    }
}
