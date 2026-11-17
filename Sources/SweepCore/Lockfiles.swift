import Darwin
import Foundation

public enum Ecosystem: String, Sendable {
    case npm, pypi
}

public struct PackageKey: Hashable, Sendable {
    public let ecosystem: Ecosystem
    public let name: String
    public let version: String

    public init(_ ecosystem: Ecosystem, _ name: String, _ version: String) {
        self.ecosystem = ecosystem
        self.name = ecosystem == .pypi ? Self.normalizePyPI(name) : name
        self.version = version
    }

    /// PEP 503: case-insensitive, runs of `-`, `_`, `.` are equivalent.
    static func normalizePyPI(_ name: String) -> String {
        var out = ""
        var lastSep = false
        for ch in name.lowercased() {
            if ch == "-" || ch == "_" || ch == "." {
                if !lastSep { out.append("-") }
                lastSep = true
            } else {
                out.append(ch)
                lastSep = false
            }
        }
        return out
    }
}

/// Every package version pinned by a lockfile under the searched folders.
/// "Needed" means a project on disk would fetch that exact version on its next install.
public final class LockfileIndex: @unchecked Sendable {
    public static let names: Set<String> = [
        "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "bun.lock", "yarn.lock",
        "uv.lock", "poetry.lock",
    ]
    /// Folders never holding a project's own lockfile, or too large to be worth walking.
    static let pruned: Set<String> = [
        "node_modules", ".git", "Library", ".Trash", ".cache", ".npm", ".bun", ".pnpm-store", ".venv", "venv",
        "site-packages", "target", ".next", ".turbo", ".nuxt", "Pictures", "Movies", "Music", ".cargo", ".rustup",
        "go", ".gradle", ".m2", "DerivedData", "Pods",
    ]

    /// Folders holding a parsed lockfile.
    public private(set) var projects: [String] = []
    /// Lockfiles found but not readable as text (e.g. binary `bun.lockb`).
    public private(set) var skipped: [String] = []
    private var users: [PackageKey: [Int32]] = [:]
    private var versionsByName: [String: Set<String>] = [:]

    /// Walks `roots` for lockfiles, skipping dependency and build folders. Parallel and
    /// name-only (getattrlistbulk), since a home folder can hold millions of source folders.
    public static func discover(
        roots: [String], maxDepth: Int = 10, threads: Int = 6, qos: QualityOfService = .utility
    ) -> (found: [String], binary: [String]) {
        let walker = NameWalker(roots: roots, maxDepth: maxDepth)
        walker.qos = qos
        walker.run(threads: threads)
        return (walker.found.sorted(), walker.binary.sorted())
    }

    public init(lockfiles: [String], binary: [String] = []) {
        skipped = binary
        for file in lockfiles {
            guard let data = FileManager.default.contents(atPath: file) else { continue }
            let leaf = (file as NSString).lastPathComponent
            let project = Int32(projects.count)
            projects.append((file as NSString).deletingLastPathComponent)
            var keys: [PackageKey] = []
            switch leaf {
            case "package-lock.json", "npm-shrinkwrap.json": keys = Self.parsePackageLock(data)
            case "pnpm-lock.yaml": keys = Self.parsePnpm(String(decoding: data, as: UTF8.self))
            case "bun.lock": keys = Self.parseBunLock(String(decoding: data, as: UTF8.self))
            case "yarn.lock": keys = Self.parseYarn(String(decoding: data, as: UTF8.self))
            case "uv.lock", "poetry.lock": keys = Self.parseTomlPackages(String(decoding: data, as: UTF8.self))
            default: break
            }
            for k in Set(keys) {
                users[k, default: []].append(project)
                versionsByName[k.ecosystem.rawValue + ":" + k.name, default: []].insert(k.version)
            }
        }
    }

    public var packageCount: Int { users.count }

    /// Folders whose lockfile pins exactly this version.
    public func projects(using key: PackageKey) -> [String] {
        (users[key] ?? []).map { projects[Int($0)] }
    }

    /// Versions of this package pinned anywhere, to tell "superseded" from "never used".
    public func pinnedVersions(of ecosystem: Ecosystem, _ name: String) -> Set<String> {
        versionsByName[ecosystem.rawValue + ":" + (ecosystem == .pypi ? PackageKey.normalizePyPI(name) : name)] ?? []
    }

    // MARK: - Parsers

    /// npm v2/v3 `packages` map, falling back to the v1 nested `dependencies` tree.
    static func parsePackageLock(_ data: Data) -> [PackageKey] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var out: [PackageKey] = []
        if let packages = json["packages"] as? [String: Any] {
            for (path, value) in packages {
                guard let range = path.range(of: "node_modules/", options: .backwards),
                      let entry = value as? [String: Any], entry["link"] as? Bool != true,
                      let version = entry["version"] as? String else { continue }
                let name = (entry["name"] as? String) ?? String(path[range.upperBound...])
                out.append(PackageKey(.npm, name, version))
            }
            return out
        }
        func walk(_ deps: [String: Any]) {
            for (name, value) in deps {
                guard let entry = value as? [String: Any] else { continue }
                if let version = entry["version"] as? String { out.append(PackageKey(.npm, name, version)) }
                if let nested = entry["dependencies"] as? [String: Any] { walk(nested) }
            }
        }
        if let deps = json["dependencies"] as? [String: Any] { walk(deps) }
        return out
    }

    /// Top-level keys of the `packages:` / `snapshots:` sections, any lockfile version:
    /// `/name/1.0.0:` (v5), `/name@1.0.0(peer):` (v6), `name@1.0.0:` and `'@s/n@1.0.0':` (v9).
    static func parsePnpm(_ text: String) -> [PackageKey] {
        var out: [PackageKey] = []
        var inPackages = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if !raw.hasPrefix(" ") {
                inPackages = raw.hasPrefix("packages:") || raw.hasPrefix("snapshots:")
                continue
            }
            guard inPackages, raw.hasPrefix("  "), !raw.hasPrefix("   "), raw.hasSuffix(":") else { continue }
            var spec = raw.dropFirst(2).dropLast()
            spec = spec.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))[...]
            if spec.hasPrefix("/") { spec = spec.dropFirst() }
            if let paren = spec.firstIndex(of: "(") { spec = spec[..<paren] }
            if let key = splitNameVersion(String(spec), ecosystem: .npm) {
                out.append(key)
            } else if let slash = spec.lastIndex(of: "/") {
                let version = String(spec[spec.index(after: slash)...])
                if version.first?.isNumber == true { out.append(PackageKey(.npm, String(spec[..<slash]), version)) }
            }
        }
        return out
    }

    /// `"name": ["name@1.2.3", ...]` entries; workspace, git and file specs carry no registry version.
    static func parseBunLock(_ text: String) -> [PackageKey] {
        var out: [PackageKey] = []
        guard let start = text.range(of: "\"packages\"") else { return out }
        let body = text[start.upperBound...]
        var i = body.startIndex
        while let open = body[i...].range(of: "[\"") {
            guard let close = body[open.upperBound...].firstIndex(of: "\"") else { break }
            if let key = splitNameVersion(String(body[open.upperBound..<close]), ecosystem: .npm) { out.append(key) }
            i = close
        }
        return out
    }

    /// Classic (`version "1.2.3"`) and Berry (`version: 1.2.3`) entries under each header line.
    static func parseYarn(_ text: String) -> [PackageKey] {
        var out: [PackageKey] = []
        var name: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if !raw.hasPrefix(" "), raw.hasSuffix(":"), !raw.hasPrefix("#"), !raw.hasPrefix("__metadata") {
                let first = raw.dropLast().split(separator: ",")[0].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                guard let at = first.dropFirst().firstIndex(of: "@") else { name = nil; continue }
                name = String(first[..<at])
            } else if let n = name, raw.hasPrefix("  version") {
                let v = raw.dropFirst(9).trimmingCharacters(in: CharacterSet(charactersIn: " :\"'"))
                out.append(PackageKey(.npm, n, v))
                name = nil
            }
        }
        return out
    }

    /// `[[package]]` tables with `name = "..."` and `version = "..."` (uv.lock, poetry.lock).
    static func parseTomlPackages(_ text: String) -> [PackageKey] {
        var out: [PackageKey] = []
        var name: String?
        var version: String?
        func flush() {
            if let name, let version { out.append(PackageKey(.pypi, name, version)) }
            name = nil
            version = nil
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix("[") {
                flush()
                continue
            }
            if raw.hasPrefix("name = ") { name = unquote(raw.dropFirst(7)) }
            if raw.hasPrefix("version = ") { version = unquote(raw.dropFirst(10)) }
        }
        flush()
        return out
    }

    private static func unquote(_ s: Substring) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
    }

    /// `name@1.2.3` or `@scope/name@1.2.3`; nil unless the version looks like a registry version.
    static func splitNameVersion(_ spec: String, ecosystem: Ecosystem) -> PackageKey? {
        guard let at = spec.dropFirst().lastIndex(of: "@") else { return nil }
        var version = String(spec[spec.index(after: at)...])
        if version.hasPrefix("npm:") { version.removeFirst(4) }
        guard version.first?.isNumber == true else { return nil }
        return PackageKey(ecosystem, String(spec[..<at]), version)
    }
}

/// Directory walk that reads only entry names and types and prunes by folder name.
private final class NameWalker: @unchecked Sendable {
    private let lock = NSCondition()
    private var stack: [(String, Int)]
    private var busy = 0
    private let maxDepth: Int
    var found: [String] = []
    var binary: [String] = []

    init(roots: [String], maxDepth: Int) {
        stack = roots.map { ($0, 0) }
        self.maxDepth = maxDepth
    }

    func run(threads: Int) {
        let group = DispatchGroup()
        for _ in 0..<threads {
            group.enter()
            let t = Thread { [self] in
                work()
                group.leave()
            }
            t.qualityOfService = qos
            t.start()
        }
        group.wait()
    }

    var qos: QualityOfService = .utility

    private func work() {
        let size = 128 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buf.deallocate() }
        while true {
            lock.lock()
            while stack.isEmpty && busy > 0 { lock.wait() }
            if stack.isEmpty {
                lock.broadcast()
                lock.unlock()
                return
            }
            let (dir, depth) = stack.removeLast()
            busy += 1
            lock.unlock()

            var subdirs: [(String, Int)] = []
            var hits: [String] = []
            var bins: [String] = []
            list(dir, buf: buf, size: size) { name, isDir in
                if isDir {
                    if depth < self.maxDepth && !LockfileIndex.pruned.contains(name) {
                        subdirs.append((dir + "/" + name, depth + 1))
                    }
                } else if LockfileIndex.names.contains(name) {
                    hits.append(dir + "/" + name)
                } else if name == "bun.lockb" {
                    bins.append(dir + "/" + name)
                }
            }

            lock.lock()
            busy -= 1
            stack.append(contentsOf: subdirs)
            found.append(contentsOf: hits)
            binary.append(contentsOf: bins)
            lock.broadcast()
            lock.unlock()
        }
    }

    private func list(_ dir: String, buf: UnsafeMutableRawPointer, size: Int, _ body: (String, Bool) -> Void) {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.commonattr = 0x8000_0000 | 0x0000_0001 | 0x0000_0008  // returned attrs, name, object type
        while true {
            let n = getattrlistbulk(fd, &al, buf, size, 0)
            if n <= 0 { return }
            var entry = buf
            for _ in 0..<n {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                var c = entry + 4
                let returned = c.loadUnaligned(as: UInt32.self)
                c += 20
                var name = ""
                if returned & 0x1 != 0 {
                    let off = Int(c.loadUnaligned(as: Int32.self))
                    name = String(cString: (c + off).assumingMemoryBound(to: CChar.self))
                    c += 8
                }
                let type = returned & 0x8 != 0 ? c.loadUnaligned(as: UInt32.self) : 0
                body(name, type == 2)
                entry += length
            }
        }
    }
}
