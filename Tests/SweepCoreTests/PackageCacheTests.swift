import Foundation
import Testing
@testable import SweepCore

private func temp() throws -> String {
    let dir = NSTemporaryDirectory() + "pkg-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

@Test func parsesPnpmLockfileVersions() {
    let text = """
    lockfileVersion: '9.0'
    importers:
      .:
        dependencies:
          react: 18.2.0
    packages:
      /old-style/1.0.0:
        resolution: {}
      /react@18.2.0:
        resolution: {}
      '@scope/pkg@2.0.0':
        resolution: {}
    snapshots:
      react-dom@18.2.0(react@18.2.0):
        dependencies: {}
    """
    let keys = Set(LockfileIndex.parsePnpm(text).map { "\($0.name)@\($0.version)" })
    #expect(keys == ["old-style@1.0.0", "react@18.2.0", "@scope/pkg@2.0.0", "react-dom@18.2.0"])
}

@Test func parsesBunYarnNpmAndTomlLockfiles() {
    let bun = """
    { "lockfileVersion": 1, "packages": {
        "react": ["react@19.0.0", "", {}, "sha512-x"],
        "@types/node": ["@types/node@22.1.0", "", {}, "sha512-y"],
        "local": ["local@workspace:packages/local"],
      } }
    """
    #expect(Set(LockfileIndex.parseBunLock(bun).map { "\($0.name)@\($0.version)" }) == ["react@19.0.0", "@types/node@22.1.0"])

    let yarn = """
    "lodash@^4.17.0", lodash@^4.17.21:
      version "4.17.21"

    "@babel/core@npm:^7.0.0":
      version: 7.24.0
    """
    #expect(Set(LockfileIndex.parseYarn(yarn).map { "\($0.name)@\($0.version)" }) == ["lodash@4.17.21", "@babel/core@7.24.0"])

    let npm = Data(#"{"lockfileVersion":3,"packages":{"":{"name":"app"},"node_modules/a":{"version":"1.0.0"},"node_modules/a/node_modules/@s/b":{"version":"2.0.0"},"node_modules/w":{"link":true}}}"#.utf8)
    #expect(Set(LockfileIndex.parsePackageLock(npm).map { "\($0.name)@\($0.version)" }) == ["a@1.0.0", "@s/b@2.0.0"])

    let npmV1 = Data(#"{"lockfileVersion":1,"dependencies":{"a":{"version":"1.0.0","dependencies":{"b":{"version":"3.0.0"}}}}}"#.utf8)
    #expect(Set(LockfileIndex.parsePackageLock(npmV1).map { "\($0.name)@\($0.version)" }) == ["a@1.0.0", "b@3.0.0"])

    let uv = """
    [[package]]
    name = "Typing_Extensions"
    version = "4.12.2"
    source = { registry = "https://pypi.org/simple" }

    [[package]]
    name = "numpy"
    version = "2.1.0"
    """
    #expect(Set(LockfileIndex.parseTomlPackages(uv).map { "\($0.name)@\($0.version)" }) == ["typing-extensions@4.12.2", "numpy@2.1.0"])
}

@Test func readsBunCacheAndClassifiesAgainstLockfiles() throws {
    let root = try temp()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let cache = root + "/.bun/install/cache"
    let fm = FileManager.default
    for d in ["react@18.2.0@@@1", "react@17.0.2@@@1", "leftpad@1.0.0@@@1", "@types/node@20.1.0@@@1"] {
        try fm.createDirectory(atPath: cache + "/" + d, withIntermediateDirectories: true)
    }
    fm.createFile(atPath: cache + "/0123abcd.npm", contents: Data("{}".utf8))
    try #"{"packages":{"react":["react@18.2.0"],"@types/node":["@types/node@20.1.0"]}}"#
        .write(toFile: root + "/bun.lock", atomically: true, encoding: .utf8)

    #expect(PackageCacheIndex.detect(path: cache, childNames: []) == .bun)
    let index = PackageCacheIndex(kind: .bun, path: cache)
    let locks = LockfileIndex(lockfiles: LockfileIndex.discover(roots: [root]).found)
    func status(_ suffix: String) -> String {
        switch index.entries.first(where: { $0.path.hasSuffix(suffix) })!.status(in: locks) {
        case .needed: return "needed"
        case .superseded: return "superseded"
        case .unreferenced: return "unreferenced"
        case .regenerable: return "regenerable"
        case .unknown: return "unknown"
        }
    }
    #expect(status("react@18.2.0@@@1") == "needed")
    #expect(status("@types/node@20.1.0@@@1") == "needed")
    #expect(status("react@17.0.2@@@1") == "superseded")
    #expect(status("leftpad@1.0.0@@@1") == "unreferenced")
    #expect(status("0123abcd.npm") == "regenerable")

    let lens = index.lens(locks: locks) { _ in (10, 10) }
    #expect(lens.groups.map(\.id) == ["superseded", "unreferenced", "regenerable", "needed"])
    #expect(lens.groups.first { $0.id == "needed" }?.deletable == false)
}

@Test func readsNpmCacacheAndPrunesIndex() throws {
    let root = try temp()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let integrity = "sha512-" + Data(repeating: 0xab, count: 64).base64EncodedString()
    let content = PackageCacheIndex.contentPath(root: root, integrity: integrity)!
    #expect(content.hasPrefix(root + "/content-v2/sha512/ab/ab/"))
    try FileManager.default.createDirectory(atPath: (content as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: content, contents: Data(count: 1000))

    let url = "https://registry.npmjs.org/@scope/pkg/-/pkg-1.2.3.tgz"
    let key = "make-fetch-happen:request-cache:" + url
    let bucket = root + "/index-v5/00/11/bucket"
    try FileManager.default.createDirectory(atPath: (bucket as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let other = #"x\t{"key":"make-fetch-happen:request-cache:https://registry.npmjs.org/other","integrity":"sha512-AAAA"}"#
    try ("h\t{\"key\":\"\(key)\",\"integrity\":\"\(integrity)\",\"size\":1000}\n" + other + "\n")
        .write(toFile: bucket, atomically: true, encoding: .utf8)

    let index = PackageCacheIndex(kind: .npm, path: root)
    let entry = index.entries.first { $0.path == content }!
    #expect(entry.key == PackageKey(.npm, "@scope/pkg", "1.2.3"))

    PackageCacheIndex.pruneIndex([entry])
    let left = try String(contentsOfFile: bucket, encoding: .utf8)
    #expect(!left.contains(key))
    #expect(left.contains("registry.npmjs.org/other"))
}

@Test func readsUvArchiveByDistInfo() throws {
    let root = try temp()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    try fm.createDirectory(atPath: root + "/archive-v0/Xyz123/numpy-2.1.0.dist-info", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: root + "/archive-v0/Abc456/typing_extensions-4.12.2.dist-info", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: root + "/wheels-v6", withIntermediateDirectories: true)
    #expect(PackageCacheIndex.detect(path: root, childNames: ["archive-v0", "wheels-v6"]) == .uv)
    let index = PackageCacheIndex(kind: .uv, path: root)
    let keys = Set(index.entries.compactMap(\.key))
    #expect(keys == [PackageKey(.pypi, "numpy", "2.1.0"), PackageKey(.pypi, "typing-extensions", "4.12.2")])
    #expect(index.entries.contains { $0.path.hasSuffix("/wheels-v6") && $0.kind == .regenerable })
}

@Test func pnpmEntryKeepsContentFilesOtherPackagesUse() throws {
    let store = try temp() + "/pnpm/store/v10"
    defer { try? FileManager.default.removeItem(atPath: store) }
    let fm = FileManager.default
    func integrity(_ byte: UInt8) -> String { "sha512-" + Data(repeating: byte, count: 64).base64EncodedString() }
    func content(_ byte: UInt8) -> String { PackageCacheIndex.contentPath(root: store, integrity: integrity(byte), flat: true)! }
    for byte: UInt8 in [0x11, 0x22, 0x33] {
        try fm.createDirectory(atPath: (content(byte) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: content(byte), contents: Data(count: 5000))
    }
    try fm.createDirectory(atPath: store + "/index/aa", withIntermediateDirectories: true)
    func index(_ name: String, _ files: [String: UInt8]) throws {
        let json: [String: Any] = ["name": name, "version": "1.0.0",
                                   "files": files.mapValues { ["integrity": integrity($0), "mode": 420, "size": 5000] }]
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: store + "/index/aa/h-\(name)@1.0.0.json"))
    }
    try index("solo", ["a.js": 0x11, "shared.js": 0x22])
    try index("other", ["b.js": 0x33, "shared.js": 0x22])

    #expect(PackageCacheIndex.detect(path: store, childNames: ["files", "index", "projects"]) == .pnpm)
    let entry = PackageCacheIndex(kind: .pnpm, path: store).entries.first { $0.key?.name == "solo" }!
    #expect(entry.companions == [content(0x11)])
    #expect(entry.allPaths.first!.hasSuffix("h-solo@1.0.0.json"))
}

@Test func readsWheelNameFromZipCentralDirectory() throws {
    let dir = try temp()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try FileManager.default.createDirectory(atPath: dir + "/src/Typing_Extensions-4.12.2.dist-info", withIntermediateDirectories: true)
    try "Name: typing_extensions".write(toFile: dir + "/src/Typing_Extensions-4.12.2.dist-info/METADATA", atomically: true, encoding: .utf8)
    try "x = 1".write(toFile: dir + "/src/typing_extensions.py", atomically: true, encoding: .utf8)
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = URL(fileURLWithPath: dir + "/src")
    zip.arguments = ["-qr", dir + "/abc.body", "."]
    try zip.run()
    zip.waitUntilExit()
    #expect(PackageCacheIndex.wheelKey(zipAt: dir + "/abc.body") == PackageKey(.pypi, "typing-extensions", "4.12.2"))
    try Data([0x1f, 0x8b, 0, 0]).write(to: URL(fileURLWithPath: dir + "/page.body"))
    #expect(PackageCacheIndex.wheelKey(zipAt: dir + "/page.body") == nil)
}

@Test func knownCachesHonourEnvironmentOverrides() throws {
    let dir = try temp()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try FileManager.default.createDirectory(atPath: dir + "/uv-here", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: dir + "/hf/hub", withIntermediateDirectories: true)
    let found = KnownCaches.find(environment: ["UV_CACHE_DIR": dir + "/uv-here", "HF_HOME": dir + "/hf"])
    #expect(found.contains(.init(label: "uv", path: dir + "/uv-here")))
    #expect(found.contains(.init(label: "Hugging Face hub", path: dir + "/hf/hub")))
    #expect(!found.contains { $0.path == dir + "/missing" })
}
