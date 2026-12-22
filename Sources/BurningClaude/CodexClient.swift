import Foundation

/// Reads a ChatGPT account's 5-hour and 7-day figures by asking Codex for them.
///
/// `codex app-server` is the JSON-RPC interface Codex's own editor extensions
/// use, and `account/rateLimits/read` fetches the current figures from OpenAI.
/// Going through it means Codex keeps its credentials to itself, token refresh
/// included: this app never opens `auth.json`. The percentages Codex writes
/// into its session logs would need no subprocess, but they are only as fresh
/// as the last prompt sent from this Mac.
enum CodexClient {

    struct Reading: Sendable {
        var account: CodexAccount
        var snapshot: UtilizationSnapshot
    }

    enum Failure: LocalizedError {
        case notInstalled
        case notSignedIn
        case apiKey
        case noWindows
        case timedOut
        case noAnswer
        case server(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "Could not find the `codex` command. Install the Codex CLI, "
                     + "which is what reports ChatGPT usage."
            case .notSignedIn:
                return "Codex is not signed in here. Run `codex login`, then refresh."
            case .apiKey:
                return "Codex is signed in with an API key, which has no 5-hour or "
                     + "7-day limit. Run `codex login` and choose ChatGPT."
            case .noWindows:
                return "This ChatGPT plan did not report a 5-hour or 7-day limit."
            case .timedOut:
                return "Codex did not answer in time."
            case .noAnswer:
                return "Codex exited without reporting usage. It may need updating."
            case .server(let message):
                return "Codex could not read usage: \(message)"
            }
        }
    }

    private static let timeout: TimeInterval = 20
    private static let accountRequest = 2
    private static let limitsRequest = 3

    static func usage(for account: CodexAccount) async throws -> Reading {
        try await withCheckedThrowingContinuation { continuation in
            // Blocks on a pipe, so it stays off the cooperative thread pool.
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    try parse(try query(home: account.home), home: account.home)
                })
            }
        }
    }

    // MARK: - Transport

    /// Runs one app-server exchange and returns the replies keyed by request id.
    private static func query(home: String) throws -> [Int: [String: Any]] {
        let process = Process()
        // Through the login shell for its PATH: an npm-installed `codex` needs
        // to find `node` as well as itself. The extra entries cover installs
        // that only an interactive shell's profile would have added.
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc",
            "exec env CODEX_HOME=\(AccountLauncher.shellQuote(home)) "
            + "PATH=\"$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.bun/bin\" "
            + "codex app-server"]

        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let writer = input.fileHandleForWriting
        // If codex is missing the pipe closes before it is written to, and the
        // resulting SIGPIPE would take the whole app down.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)

        do { try process.run() } catch { throw Failure.notInstalled }
        defer {
            // Closing stdin is how app-server is asked to exit. It is given a
            // while before being killed, because it may be in the middle of
            // saving a refreshed login.
            try? writer.close()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
                if process.isRunning { process.terminate() }
            }
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let messages: [[String: Any]] = [
            ["id": 1, "method": "initialize",
             "params": ["clientInfo": ["name": "burning-claude", "version": version]]],
            ["method": "initialized"],
            ["id": accountRequest, "method": "account/read", "params": [String: Any]()],
            ["id": limitsRequest, "method": "account/rateLimits/read"],
        ]
        for message in messages {
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(0x0A)
            // A failed write means the process is gone; the read below says why.
            try? writer.write(contentsOf: line)
        }

        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var replies: [Int: [String: Any]] = [:]
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)

        while replies[accountRequest] == nil || replies[limitsRequest] == nil {
            // Polled rather than simply read, so a hung process cannot leave
            // the refresh waiting forever.
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw Failure.timedOut }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(remaining * 1000) + 1)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw Failure.timedOut }

            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                process.waitUntilExit()
                // 127 is "command not found", from the shell or from env.
                throw process.terminationStatus == 127 ? Failure.notInstalled : Failure.noAnswer
            }
            buffer.append(contentsOf: chunk[0..<count])

            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                // Anything else on stdout is a notification or profile chatter.
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      object["method"] == nil,
                      let id = (object["id"] as? NSNumber)?.intValue
                else { continue }
                replies[id] = object
            }
        }
        return replies
    }

    // MARK: - Parsing

    static func parse(
        _ replies: [Int: [String: Any]], home: String, now: Date = Date()
    ) throws -> Reading {
        // Checked first: signed out, the limits request fails too, with a
        // message that says less about what to do.
        if let result = replies[accountRequest]?["result"] as? [String: Any] {
            guard let account = result["account"] as? [String: Any] else { throw Failure.notSignedIn }
            if account["type"] as? String == "apiKey" { throw Failure.apiKey }
        }
        if let error = replies[limitsRequest]?["error"] as? [String: Any] {
            throw Failure.server(error["message"] as? String ?? "unknown error")
        }
        guard let result = replies[limitsRequest]?["result"] as? [String: Any],
              let limits = result["rateLimits"] as? [String: Any]
        else { throw Failure.noAnswer }

        let profile = (replies[accountRequest]?["result"] as? [String: Any])?["account"] as? [String: Any]
        let account = CodexAccount(
            home: home,
            email: profile?["email"] as? String,
            planType: (limits["planType"] as? String) ?? (profile?["planType"] as? String),
            accountID: result["accountId"] as? String
        )

        var snapshot = UtilizationSnapshot(accountUUID: account.accountUUID, fetchedAt: now)
        for (key, fallback) in [("primary", LimitKind.session), ("secondary", .weekly)] {
            guard let window = limits[key] as? [String: Any],
                  let percent = (window["usedPercent"] as? NSNumber)?.doubleValue,
                  let kind = kind(minutes: (window["windowDurationMins"] as? NSNumber)?.intValue,
                                  fallback: fallback)
            else { continue }
            let limit = UtilizationSnapshot.Limit(
                percent: Int(percent.rounded()),
                resetsAt: (window["resetsAt"] as? NSNumber)
                    .map { Date(timeIntervalSince1970: $0.doubleValue) } ?? .distantFuture
            )
            if kind == .session { snapshot.fiveHour = limit } else { snapshot.sevenDay = limit }
        }
        guard snapshot.fiveHour != nil || snapshot.sevenDay != nil else { throw Failure.noWindows }
        return Reading(account: account, snapshot: snapshot)
    }

    /// Goes by the stated length, not the position: some plans report only a
    /// weekly window, and report it as `primary`. A window of any other length
    /// is dropped rather than shown under a heading that is wrong for it.
    private static func kind(minutes: Int?, fallback: LimitKind) -> LimitKind? {
        switch minutes {
        case nil:    return fallback
        case 300:    return .session
        case 10_080: return .weekly
        default:     return nil
        }
    }
}
