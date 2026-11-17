import Darwin
import Foundation

/// One deletable thing in a package manager's cache.
public struct CacheEntry: Sendable {
    public enum Kind: Sendable {
        /// A downloaded or unpacked package version.
        case package
        /// Registry metadata, build artefacts and the like: refetched or rebuilt on demand.
        case regenerable
    }

    public let path: String
    public let key: PackageKey?
    public let kind: Kind
    /// Allocated bytes when cheap to know (single files); folders are sized from the scan tree.
    public let size: Int64?
    /// npm cacache index bucket and the line key naming this entry, dropped when it is deleted.
    public let indexBucket: String?
    public let indexKey: String?
    /// Other files deleted with this entry (pip response headers, pnpm content files).
    public var companions: [String] = []
    /// Bytes freed when known up front; nil means `size`.
    public var realSize: Int64?

    public var allPaths: [String] { [path] + companions }

    init(path: String, key: PackageKey?, kind: Kind, size: Int64?, indexBucket: String? = nil, indexKey: String? = nil,
         companions: [String] = [], realSize: Int64? = nil) {
        self.path = path
        self.key = key
        self.kind = kind
        self.size = size
        self.indexBucket = indexBucket
        self.indexKey = indexKey
        self.companions = companions
        self.realSize = realSize
    }
}

/// Reads bun, npm (cacache) and uv caches into package-version entries.
public final class PackageCacheIndex: @unchecked Sendable {
    public enum Kind: String, Sendable {
        case bun = "bun cache", npm = "npm cache", uv = "uv cache"
        case pnpm = "pnpm store", pnpmMetadata = "pnpm metadata cache", pip = "pip cache"

        public var badge: String {
            switch self {
            case .bun: return "bun"
            case .npm: return "npm"
            case .uv: return "uv"
            case .pnpm, .pnpmMetadata: return "pnpm"
            case .pip: return "pip"
            }
        }
    }

    public let kind: Kind
    public let path: String
    public private(set) var entries: [CacheEntry] = []

    /// Recognises a cache root from its own folder names.
    public static func detect(path: String, childNames: [String]) -> Kind? {
        let names = Set(childNames)
        if path.hasSuffix("/.bun/install/cache") { return .bun }
        if names.contains("index-v5") && names.contains("content-v2") { return .npm }
        if names.contains("archive-v0") && names.contains(where: { $0.hasPrefix("sdists-v") || $0.hasPrefix("wheels-v") }) {
            return .uv
        }
        // A versioned store folder (v10) with JSON package indexes.
        if names.isSuperset(of: ["files", "index"]) && path.contains("pnpm") { return .pnpm }
        if path.hasSuffix("/pnpm") && names.contains(where: { $0.hasPrefix("metadata") }) { return .pnpmMetadata }
        if names.contains("http-v2") || (names.contains("http") && names.contains("wheels")) { return .pip }
        return nil
    }

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
        switch kind {
        case .bun: loadBun()
        case .npm: loadNpm()
        case .uv: loadUv()
        case .pnpm: loadPnpm()
        case .pnpmMetadata: loadWholeFolders()
        case .pip: loadPip()
        }
    }

    private static func allocSize(_ p: String) -> Int64? {
        var st = stat()
        return lstat(p, &st) == 0 ? Int64(st.st_blocks) * 512 : nil
    }

    /// APFS private size (bytes freed on delete), or the allocated size where unsupported.
    static func privateSize(_ p: String) -> Int64 {
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.forkattr = 0x0000_0008  // ATTR_CMNEXT_PRIVATESIZE
        var buf = (UInt32(0), Int64(0))
        let ok = withUnsafeMutableBytes(of: &buf) { raw in
            getattrlist(p, &al, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW) | 0x20) == 0
        }
        return ok && buf.0 >= 12 ? buf.1 : (allocSize(p) ?? 0)
    }

    // MARK: bun

    /// `<name>@<version>@@@<n>` folders, scoped ones under `@scope/`; `*.npm` files are manifests.
    private func loadBun() {
        let fm = FileManager.default
        func add(_ dir: String, _ entryName: String, scope: String?) {
            let p = dir + "/" + entryName
            if entryName.hasSuffix(".npm") {
                entries.append(CacheEntry(path: p, key: nil, kind: .regenerable, size: Self.allocSize(p),
                                          indexBucket: nil, indexKey: nil))
                return
            }
            guard let marker = entryName.range(of: "@@@") else { return }
            let spec = String(entryName[..<marker.lowerBound])
            let full = scope.map { $0 + "/" + spec } ?? spec
            if let key = LockfileIndex.splitNameVersion(full, ecosystem: .npm) {
                entries.append(CacheEntry(path: p, key: key, kind: .package, size: nil, indexBucket: nil, indexKey: nil))
            }
        }
        for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] {
            if name.hasPrefix("@"), !name.contains("@@@") {
                for inner in (try? fm.contentsOfDirectory(atPath: path + "/" + name)) ?? [] {
                    add(path + "/" + name, inner, scope: name)
                }
            } else {
                add(path, name, scope: nil)
            }
        }
    }

    // MARK: npm

    /// `index-v5` bucket lines are `<sha1>\t<json>`; tarball keys name the package, `integrity`
    /// locates the content file. Other keys (packuments) are registry metadata.
    private func loadNpm() {
        guard let e = FileManager.default.enumerator(atPath: path + "/index-v5") else { return }
        var seenContent: Set<String> = []
        while let rel = e.nextObject() as? String {
            let bucket = path + "/index-v5/" + rel
            guard let text = try? String(contentsOfFile: bucket, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                guard let tab = line.firstIndex(of: "\t"),
                      let json = try? JSONSerialization.jsonObject(with: Data(line[line.index(after: tab)...].utf8)) as? [String: Any],
                      let key = json["key"] as? String, let integrity = json["integrity"] as? String,
                      let content = Self.contentPath(root: path, integrity: integrity),
                      seenContent.insert(content).inserted else { continue }
                let url = key.replacingOccurrences(of: "make-fetch-happen:request-cache:", with: "")
                let pkg = Self.tarballKey(url)
                entries.append(CacheEntry(
                    path: content, key: pkg, kind: pkg == nil ? .regenerable : .package,
                    size: Self.allocSize(content), indexBucket: bucket, indexKey: key))
            }
        }
    }

    /// `sha512-<base64>` → `content-v2/sha512/ab/cd/<rest of hex>` (npm), or with `flat`
    /// → `files/ab/<rest of hex>` (pnpm).
    static func contentPath(root: String, integrity: String, flat: Bool = false) -> String? {
        let first = integrity.split(separator: " ")[0]
        guard let dash = first.firstIndex(of: "-"),
              let digest = Data(base64Encoded: String(first[first.index(after: dash)...])) else { return nil }
        let algo = first[..<dash]
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        guard hex.count > 4 else { return nil }
        if flat { return "\(root)/files/\(hex.prefix(2))/\(hex.dropFirst(2))" }
        let a = hex.prefix(2), b = hex.dropFirst(2).prefix(2), rest = hex.dropFirst(4)
        return "\(root)/content-v2/\(algo)/\(a)/\(b)/\(rest)"
    }

    /// `https://registry.npmjs.org/@scope/name/-/name-1.2.3.tgz` → `@scope/name` 1.2.3.
    static func tarballKey(_ url: String) -> PackageKey? {
        guard let dash = url.range(of: "/-/"), url.hasSuffix(".tgz"),
              let host = url.range(of: "://") else { return nil }
        let afterHost = url[host.upperBound...]
        guard let slash = afterHost.firstIndex(of: "/") else { return nil }
        let name = String(url[afterHost.index(after: slash)..<dash.lowerBound]).removingPercentEncoding ?? ""
        let file = url[dash.upperBound...].dropLast(4)
        let leaf = name.split(separator: "/").last.map(String.init) ?? name
        guard !name.isEmpty, file.hasPrefix(leaf + "-") else { return nil }
        return PackageKey(.npm, name, String(file.dropFirst(leaf.count + 1)))
    }

    /// Drops the index lines of deleted entries so npm sees a clean miss and refetches.
    public static func pruneIndex(_ deleted: [CacheEntry]) {
        var byBucket: [String: Set<String>] = [:]
        for e in deleted {
            if let b = e.indexBucket, let k = e.indexKey { byBucket[b, default: []].insert(k) }
        }
        for (bucket, keys) in byBucket {
            guard let text = try? String(contentsOfFile: bucket, encoding: .utf8) else { continue }
            let kept = text.split(separator: "\n").filter { line in
                !keys.contains { line.contains("\"key\":\"\($0)\"") }
            }
            if kept.isEmpty {
                try? FileManager.default.removeItem(atPath: bucket)
            } else {
                try? (kept.joined(separator: "\n") + "\n").write(toFile: bucket, atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: pnpm

    /// v10 store: `index/xx/<hash>-<name>@<version>.json` lists each file's integrity; contents live
    /// content-addressed in `files/xx/<hex>` (`-exec` suffix for executables). An entry deletes its
    /// index file plus the content files no other package in the store uses.
    private func loadPnpm() {
        let fm = FileManager.default
        struct Pkg { let index: String; let key: PackageKey?; let files: [String] }
        var pkgs: [Pkg] = []
        var owners: [String: Int] = [:]
        guard let e = fm.enumerator(atPath: path + "/index") else { return }
        while let rel = e.nextObject() as? String {
            guard rel.hasSuffix(".json") else { continue }
            let file = path + "/index/" + rel
            guard let data = fm.contents(atPath: file),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            var key: PackageKey?
            if let name = json["name"] as? String, let version = json["version"] as? String {
                key = PackageKey(.npm, name, version)
            }
            var contents: [String] = []
            for case let (_, info as [String: Any]) in (json["files"] as? [String: Any]) ?? [:] {
                guard let integrity = info["integrity"] as? String,
                      var content = Self.contentPath(root: path, integrity: integrity, flat: true) else { continue }
                if let mode = info["mode"] as? Int, mode & 0o111 != 0 { content += "-exec" }
                contents.append(content)
            }
            for c in Set(contents) { owners[c, default: 0] += 1 }
            pkgs.append(Pkg(index: file, key: key, files: Array(Set(contents))))
        }
        for p in pkgs {
            let own = p.files.filter { owners[$0] == 1 && fm.fileExists(atPath: $0) }
            let size = own.reduce(Self.allocSize(p.index) ?? 0) { $0 + (Self.allocSize($1) ?? 0) }
            let real = own.reduce(Self.allocSize(p.index) ?? 0) { $0 + Self.privateSize($1) }
            entries.append(CacheEntry(path: p.index, key: p.key, kind: p.key == nil ? .regenerable : .package,
                                      size: size, companions: own, realSize: real))
        }
        // pnpm 10's `projects/` links name the projects using this store; nothing to delete there.
    }

    /// Every child folder is regenerable metadata (pnpm's registry cache).
    private func loadWholeFolders() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            entries.append(CacheEntry(path: path + "/" + name, key: nil, kind: .regenerable, size: nil))
        }
    }

    // MARK: pip

    /// `http-v2/…/<sha224>` header + `.body`: wheel bodies are zips named by their `.dist-info`;
    /// everything else (index pages, sdists) is regenerable. `wheels/` holds locally built wheels.
    private func loadPip() {
        guard let e = FileManager.default.enumerator(atPath: path) else { return }
        while let rel = e.nextObject() as? String {
            let p = path + "/" + rel
            if rel.hasSuffix(".body") {
                let header = String(p.dropLast(5))
                let key = Self.wheelKey(zipAt: p)
                entries.append(CacheEntry(
                    path: p, key: key, kind: key == nil ? .regenerable : .package,
                    size: (Self.allocSize(p) ?? 0) + (Self.allocSize(header) ?? 0),
                    companions: FileManager.default.fileExists(atPath: header) ? [header] : []))
            } else if rel.hasSuffix(".whl") {
                let parts = (rel as NSString).lastPathComponent.split(separator: "-")
                let key = parts.count >= 2 ? PackageKey(.pypi, String(parts[0]), String(parts[1])) : nil
                entries.append(CacheEntry(path: p, key: key, kind: .package, size: Self.allocSize(p)))
            }
        }
    }

    /// Reads a zip's central directory for `<name>-<version>.dist-info/`.
    static func wheelKey(zipAt path: String) -> PackageKey? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 2), head == Data([0x50, 0x4b]),
              let end = try? h.seekToEnd(), end > 22 else { return nil }
        let tailLen = min(end, 66_000)
        try? h.seek(toOffset: end - tailLen)
        guard let tail = try? h.readToEnd() else { return nil }
        let bytes = [UInt8](tail)
        func u16(_ a: [UInt8], _ i: Int) -> Int { Int(a[i]) | Int(a[i + 1]) << 8 }
        func u32(_ a: [UInt8], _ i: Int) -> Int { u16(a, i) | u16(a, i + 2) << 16 }
        guard let eocd = stride(from: bytes.count - 22, through: 0, by: -1).first(where: {
            bytes[$0] == 0x50 && bytes[$0 + 1] == 0x4b && bytes[$0 + 2] == 5 && bytes[$0 + 3] == 6
        }) else { return nil }
        let cdSize = u32(bytes, eocd + 12), cdOffset = u32(bytes, eocd + 16)
        try? h.seek(toOffset: UInt64(cdOffset))
        guard let cd = try? h.read(upToCount: cdSize) else { return nil }
        let dir = [UInt8](cd)
        var i = 0
        while i + 46 <= dir.count, dir[i] == 0x50, dir[i + 1] == 0x4b, dir[i + 2] == 1, dir[i + 3] == 2 {
            let nameLen = u16(dir, i + 28), extra = u16(dir, i + 30), comment = u16(dir, i + 32)
            guard i + 46 + nameLen <= dir.count else { break }
            let name = String(decoding: dir[(i + 46)..<(i + 46 + nameLen)], as: UTF8.self)
            if let r = name.range(of: ".dist-info/") {
                let stem = name[..<r.lowerBound]
                if let dash = stem.lastIndex(of: "-") {
                    return PackageKey(.pypi, String(stem[..<dash]), String(stem[stem.index(after: dash)...]))
                }
            }
            i += 46 + nameLen + extra + comment
        }
        return nil
    }

    // MARK: uv

    /// `archive-v0/<id>/` holds one unpacked wheel, named by its `<name>-<version>.dist-info`.
    /// The other buckets (sdists, git checkouts, simple index, built wheels) are regenerable.
    private func loadUv() {
        let fm = FileManager.default
        for bucket in (try? fm.contentsOfDirectory(atPath: path)) ?? [] {
            let b = path + "/" + bucket
            guard bucket != "archive-v0" else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: b, isDirectory: &isDir), isDir.boolValue else { continue }
            entries.append(CacheEntry(path: b, key: nil, kind: .regenerable, size: nil, indexBucket: nil, indexKey: nil))
        }
        let archive = path + "/archive-v0"
        for id in (try? fm.contentsOfDirectory(atPath: archive)) ?? [] {
            let dir = archive + "/" + id
            let info = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).first { $0.hasSuffix(".dist-info") }
            var key: PackageKey?
            if let info, let dash = info.dropLast(10).lastIndex(of: "-") {
                key = PackageKey(.pypi, String(info[..<dash]), String(info[info.index(after: dash)...].dropLast(10)))
            }
            entries.append(CacheEntry(path: dir, key: key, kind: .package, size: nil, indexBucket: nil, indexKey: nil))
        }
    }
}

extension CacheEntry {
    public enum Status: Sendable {
        /// Some lockfile pins this exact version.
        case needed(projects: [String])
        /// Lockfiles pin this package, but only other versions.
        case superseded(pinned: Set<String>)
        /// No lockfile found mentions this package.
        case unreferenced
        /// Metadata or build output; refetched or rebuilt on demand.
        case regenerable
        /// A package folder whose name and version could not be read.
        case unknown

        /// Safe to delete without making any project found on disk re-download it.
        public var isUnneeded: Bool {
            switch self {
            case .superseded, .unreferenced, .regenerable: return true
            case .needed, .unknown: return false
            }
        }
    }

    public func status(in locks: LockfileIndex) -> Status {
        guard kind == .package else { return .regenerable }
        guard let key else { return .unknown }
        let users = locks.projects(using: key)
        if !users.isEmpty { return .needed(projects: users) }
        let pinned = locks.pinnedVersions(of: key.ecosystem, key.name)
        return pinned.isEmpty ? .unreferenced : .superseded(pinned: pinned)
    }
}

/// A set of cache entries shown and deleted as one row.
public struct CacheGroup: Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let entries: [CacheEntry]
    public let reported: Int64
    public let real: Int64
    public let deletable: Bool
}

extension PackageCacheIndex {
    public struct Lens: Sendable {
        public var annotations: [String: PathAnnotation] = [:]
        public var groups: [CacheGroup] = []
    }

    /// Labels every entry with its lockfile status and groups the entries no project needs.
    /// `size` reports the tree's (reported, real) bytes for an entry.
    public func lens(locks: LockfileIndex, size: (CacheEntry) -> (Int64, Int64)) -> Lens {
        var lens = Lens()
        var buckets: [String: (entries: [CacheEntry], reported: Int64, real: Int64)] = [:]
        for e in entries {
            let (reported, real) = size(e)
            let status = e.status(in: locks)
            let bucket: String
            let subtitle: String
            switch status {
            case .needed(let projects):
                bucket = "needed"
                let names = projects.map(Self.shortProject)
                subtitle = "pinned by \(projects.count) project\(projects.count == 1 ? "" : "s"): "
                    + names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " +\(names.count - 3)" : "")
            case .superseded(let pinned):
                bucket = "superseded"
                let versions = pinned.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                subtitle = "not needed · projects pin " + versions.prefix(3).joined(separator: ", ")
            case .unreferenced:
                bucket = "unreferenced"
                subtitle = "not needed · no lockfile found mentions it"
            case .regenerable:
                bucket = "regenerable"
                subtitle = "metadata or build cache · refetched on demand"
            case .unknown:
                bucket = "unknown"
                subtitle = "package name not readable"
            }
            var b = buckets[bucket] ?? ([], 0, 0)
            b.entries.append(e)
            b.reported += reported
            b.real += real
            buckets[bucket] = b
            let title = e.key.map { "\($0.name) \($0.version)" } ?? (e.path as NSString).lastPathComponent
            lens.annotations[e.path] = PathAnnotation(
                title: title, subtitle: subtitle, reported: reported, real: real, warning: bucket == "needed")
        }

        let order: [(String, String, String, Bool)] = [
            ("superseded", "Superseded versions", "lockfiles pin other versions of these", true),
            ("unreferenced", "Unreferenced packages", "no lockfile found mentions these", true),
            ("regenerable", "Metadata & build caches", "refetched or rebuilt on demand", true),
            ("needed", "Pinned by lockfiles", "a project on disk would refetch these", false),
            ("unknown", "Unrecognised entries", "left alone", false),
        ]
        for (key, title, note, deletable) in order {
            guard let b = buckets[key], !b.entries.isEmpty else { continue }
            lens.groups.append(CacheGroup(
                id: key, title: "\(title) (\(b.entries.count.formatted()))", subtitle: note,
                entries: b.entries, reported: b.reported, real: b.real, deletable: deletable))
        }

        let unneeded = lens.groups.filter(\.deletable).reduce(Int64(0)) { $0 + $1.real }
        lens.annotations[path] = PathAnnotation(
            title: (path as NSString).lastPathComponent,
            subtitle: "\(kind.rawValue) · checked against \(locks.projects.count.formatted()) lockfiles · "
                + "\(ByteFormat.string(unneeded)) not needed")
        if kind == .uv {
            lens.annotations[path + "/archive-v0"] = PathAnnotation(
                title: "archive-v0", subtitle: "unpacked wheels, named by hash")
        }
        return lens
    }

    /// `~/dev/sample/notes-app` → `sample/notes-app`.
    static func shortProject(_ path: String) -> String {
        path.split(separator: "/").suffix(2).joined(separator: "/")
    }
}
