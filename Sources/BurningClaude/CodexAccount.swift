import Foundation

/// Which service an account belongs to. Decides wording and badges only — both
/// report the same 5-hour and 7-day pair, so everything else is shared.
enum Provider {
    case claude
    case chatGPT
}

/// A ChatGPT account, addressed by the Codex home directory it is signed in to.
///
/// Codex keeps one signed-in account per `CODEX_HOME`, exactly as Claude Code
/// does per config directory, so the directory is the identity and the rest is
/// what Codex last reported about whoever is signed in there. No credential is
/// held here or anywhere else in this app.
struct CodexAccount: Codable, Identifiable, Hashable, Sendable {
    var home: String
    var email: String?
    var planType: String?
    var accountID: String?

    var id: String { home }

    /// Namespaced so it cannot collide with a Claude account, and carrying the
    /// account as well as the directory so that signing in as someone else
    /// starts with clean alert state.
    var accountUUID: String { "codex:\(home)#\(accountID ?? "")" }

    var label: String { email ?? (home as NSString).abbreviatingWithTildeInPath }

    var planLabel: String {
        guard let planType, !planType.isEmpty else { return "ChatGPT" }
        return "ChatGPT \(planType.capitalized)"
    }

    var asAccount: Account {
        Account(
            uuid: accountUUID,
            email: label,
            displayName: label,
            organizationName: "\(planLabel) · Codex",
            organizationUUID: "",
            billingType: "",
            rateLimitTier: planType ?? ""
        )
    }

    /// Codex homes present on this Mac. Suggestions only, like
    /// `ConfigDiscovery` — nothing is tracked until the user adds it.
    static func discover() -> [CodexAccount] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates = [home.appendingPathComponent(".codex").path]
        if let fromEnv = ProcessInfo.processInfo.environment["CODEX_HOME"], !fromEnv.isEmpty {
            candidates.append(fromEnv)
        }
        let siblings = (try? fm.contentsOfDirectory(atPath: home.path)) ?? []
        candidates += siblings.filter { $0.hasPrefix(".codex-") }.sorted()
            .map { home.appendingPathComponent($0).path }

        var seen = Set<String>()
        return candidates
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            .filter { path in
                // `auth.json` is absent when Codex stores its login in the
                // keychain, so its other state counts too.
                ["auth.json", "config.toml", "sessions"].contains {
                    fm.fileExists(atPath: (path as NSString).appendingPathComponent($0))
                }
            }
            .filter { seen.insert($0).inserted }
            .map { CodexAccount(home: $0) }
    }
}
