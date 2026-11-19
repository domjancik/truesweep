import AppKit
import Foundation
import Security

/// Updates from GitHub releases. CI publishes a release for every push to main, signed with
/// the same identity, so the new bundle keeps the old one's privacy grants.
///
/// Only release builds update themselves: `scripts/release.sh` sets `TrueSweepAutoUpdate` in
/// Info.plist. Local builds from `bundle.sh` never replace themselves with a download.
@MainActor
final class Updater: ObservableObject {
    struct Release {
        let version: String
        let zip: URL
        let page: URL
    }

    @Published var available: Release?
    @Published var status: String?
    @Published var error: String?

    let enabled = Bundle.main.object(forInfoDictionaryKey: "TrueSweepAutoUpdate") as? Bool == true
        && Bundle.main.bundleURL.pathExtension == "app"
    private var timer: Timer?

    init() {
        guard enabled else { return }
        Task { await check(userInitiated: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { await self?.check(userInitiated: false) }
        }
    }

    func check(userInitiated: Bool) async {
        do {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Diagnostics.repo)/releases/latest")!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
                  let zip = (json["assets"] as? [[String: Any]])?.first(where: { $0["name"] as? String == "TrueSweep.zip" })?["browser_download_url"] as? String
            else { throw UpdateError("No TrueSweep.zip in the latest release.") }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            if Self.isNewer(version, than: Diagnostics.version) {
                available = Release(version: version, zip: URL(string: zip)!, page: page)
                Diagnostics.log("update available: \(version)")
            } else {
                available = nil
                if userInitiated { status = "TrueSweep \(Diagnostics.version) is the latest version." }
            }
        } catch {
            Diagnostics.log("update check failed: \(error)")
            if userInitiated { self.error = "Could not check for updates: \(error.localizedDescription)" }
        }
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Downloads the release, checks it is signed by the same identity as this app,
    /// swaps the bundle in place and relaunches.
    func install(_ release: Release) {
        status = "Downloading \(release.version)…"
        Diagnostics.log("installing update \(release.version)")
        let current = Bundle.main.bundleURL
        Task.detached {
            do {
                let fm = FileManager.default
                let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: current, create: true)
                defer { try? fm.removeItem(at: work) }
                let (download, _) = try await URLSession.shared.download(from: release.zip)
                let zip = work.appendingPathComponent("TrueSweep.zip")
                try fm.moveItem(at: download, to: zip)
                try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
                let fresh = work.appendingPathComponent("TrueSweep.app")
                try Self.verifySameSigner(fresh, as: current)
                _ = try fm.replaceItemAt(current, withItemAt: fresh)
                Diagnostics.log("update \(release.version) installed")
                await MainActor.run { Self.relaunch(current) }
            } catch {
                Diagnostics.log("update failed: \(error)")
                await MainActor.run {
                    self.status = nil
                    self.error = "Update failed: \(error.localizedDescription)\nYou can download it from \(release.page.absoluteString)"
                }
            }
        }
    }

    private nonisolated static func verifySameSigner(_ fresh: URL, as current: URL) throws {
        var currentCode: SecStaticCode?, freshCode: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(current as CFURL, [], &currentCode) == errSecSuccess, let currentCode,
              SecCodeCopyDesignatedRequirement(currentCode, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(fresh as CFURL, [], &freshCode) == errSecSuccess, let freshCode
        else { throw UpdateError("Could not read code signatures.") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(freshCode, flags, requirement) == errSecSuccess else {
            throw UpdateError("The download is not signed by the same identity as this app.")
        }
    }

    private nonisolated static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError("\(tool) exited with \(p.terminationStatus)") }
    }

    /// Opens the new bundle once this process has exited.
    private static func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; open \"$0\"", app.path]
        try? p.run()
        NSApp.terminate(nil)
    }
}

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
