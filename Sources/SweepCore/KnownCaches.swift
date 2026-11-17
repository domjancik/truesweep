import Foundation

/// Default locations of the caches TrueSweep understands, honouring their environment overrides.
public enum KnownCaches {
    public struct Location: Sendable, Hashable {
        public let label: String
        public let path: String
    }

    /// Locations that exist on this Mac.
    public static func find(environment env: [String: String] = ProcessInfo.processInfo.environment) -> [Location] {
        let home = NSHomeDirectory()
        let lib = home + "/Library/Caches"
        let hfHome = env["HF_HOME"] ?? home + "/.cache/huggingface"
        var candidates: [(String, String?)] = [
            ("Hugging Face hub", env["HF_HUB_CACHE"] ?? hfHome + "/hub"),
            ("bun", env["BUN_INSTALL_CACHE_DIR"] ?? (env["BUN_INSTALL"] ?? home + "/.bun") + "/install/cache"),
            ("npm", (env["npm_config_cache"] ?? home + "/.npm") + "/_cacache"),
            ("uv", env["UV_CACHE_DIR"] ?? home + "/.cache/uv"),
            ("uv", lib + "/uv"),
            ("pip", env["PIP_CACHE_DIR"] ?? lib + "/pip"),
            ("pnpm metadata", lib + "/pnpm"),
        ]
        // pnpm keeps one folder per store layout version; v10 is the JSON-indexed one.
        for store in [env["PNPM_HOME"].map { $0 + "/store" }, home + "/Library/pnpm/store"].compactMap({ $0 }) {
            candidates.append(("pnpm store", store + "/v10"))
        }
        var seen: Set<String> = []
        return candidates.compactMap { label, path in
            guard let path, FileManager.default.fileExists(atPath: path), seen.insert(path).inserted else { return nil }
            return Location(label: label, path: path)
        }
    }
}
