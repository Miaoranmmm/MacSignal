import CFNetwork
import Foundation

/// Antigravity's quota, read with its CLI's `agy usage --json`, which asks Google for the signed-in
/// account's quota. Antigravity passes no quota to its hooks, so the app reads it while its cell can
/// show, like Claude Code's (see ClaudeUsage). One read takes several seconds.
final class AntigravityUsage {
    /// Where the Antigravity CLI installs `agy` (an app started from the Dock has no shell PATH).
    static let commands = ["~/.local/bin/agy", "/usr/local/bin/agy", "/opt/homebrew/bin/agy"]

    /// The `agy` command; nil without the CLI, so no quota can be read.
    static var command: String? {
        commands.lazy.map { NSString(string: $0).expandingTildeInPath }.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// Called on the main thread with each quota read.
    var onQuota: ((AgentQuota) -> Void)?
    /// Called on the main thread when `signedOut` changes.
    var onSignedOutChange: (() -> Void)?
    /// `agy` is not signed in: only signing in with it brings the quota back.
    private(set) var signedOut = false
    private var busy = false
    private var lastError: String?

    /// Reads the quota now unless a read is under way. Call on the main thread.
    func refresh() {
        guard !busy, let path = Self.command else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // The CLI reads the proxy only from the environment, like Claude Code.
            let environment = ClaudeUsage.proxyEnvironment(
                system: CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:],
                inherited: ProcessInfo.processInfo.environment)
            // Without --log-file each run leaves a new log in ~/.gemini/antigravity-cli/log.
            let result = ClaudeUsage.run(path, ["--log-file", "/dev/null", "usage", "--json"], environment: environment)
            let quota = result.flatMap { $0.status == 0 ? Self.quota(from: $0.output, captured: Date().timeIntervalSince1970) : nil }
            let failure = quota != nil ? nil : result.map { Self.failure(output: $0.output, errors: $0.errors) }
            let error = failure.map { "Antigravity usage: agy exited \(result?.status ?? 0): " + $0 }
                ?? (result == nil ? "Antigravity usage: agy did not finish" : nil)
            // 「Error: Please sign in to view account usage. …」
            let signedOut = failure?.localizedCaseInsensitiveContains("sign in") == true
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if let quota { self.onQuota?(quota) }
                if result != nil, signedOut != self.signedOut {
                    self.signedOut = signedOut
                    self.onSignedOutChange?()
                }
                // The same failure every 5 minutes is logged once.
                if let error, error != self.lastError { agentLog(error) }
                self.lastError = error
            }
        }
    }

    /// {"command": {"data": {"groups": [{"name": "Gemini Models", "buckets": [{"window": "5h",
    /// "remaining_fraction": 0.95, "reset_time": "2026-12-03T07:21:43Z"}, …]}, …]}}}. A group not used
    /// yet resets at 1970, so its windows count as reset.
    static func quota(from data: Data, captured: Double) -> AgentQuota? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = ((object["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
        else { return nil }
        let windows = groups.flatMap { group -> [AgentQuota.Window] in
            // 「Gemini Models」 → 「Gemini」.
            let name = (group["name"] as? String)?
                .replacingOccurrences(of: #"(^|\s+)models$"#, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespaces)
            return (group["buckets"] as? [[String: Any]] ?? []).compactMap { bucket in
                guard let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue,
                      let resets = (bucket["reset_time"] as? String).flatMap(parseTimestamp) else { return nil }
                return AgentQuota.Window(used: min(100, max(0, (1 - remaining) * 100)),
                                         minutes: ["5h": 300, "weekly": 10080][bucket["window"] as? String ?? ""],
                                         resets: resets.timeIntervalSince1970, group: name?.isEmpty == false ? name : nil)
            }
        }
        return windows.isEmpty ? nil : AgentQuota(agent: "antigravity", windows: windows, captured: captured)
    }

    /// What `agy` said instead of a quota: its error output (signed out: 「Error: Please sign in to
    /// view account usage. …」), else the "response" of its reply.
    static func failure(output: Data, errors: Data) -> String {
        let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
        let error = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = !error.isEmpty ? error : (object?["response"] as? String) ?? String(decoding: output, as: UTF8.self)
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "no quota in the reply" : String(line.prefix(200))
    }
}
