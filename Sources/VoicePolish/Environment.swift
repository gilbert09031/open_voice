import Foundation

/// Finds the CLIs without a login shell; a Finder-launched app only has a minimal PATH.
package enum CLILocator {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]

    package static func find(_ name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let path = cache[name], access(path, X_OK) == 0 { return path }
        let path = searchDirectories().lazy.map { $0 + "/" + name }.first { access($0, X_OK) == 0 }
        cache[name] = path
        return path
    }

    static func searchDirectories() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var directories = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.claude/local"]
        let cellar = "/opt/homebrew/Cellar/node"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: cellar)) ?? []
        directories += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(cellar)/\($0)/bin" }
        return directories
    }
}

package enum CLIEnvironment {
    /// The user's environment minus API keys and agent-session variables, so subscription login is used.
    package static func make(executable: String) -> [String: String] {
        let removed: Set<String> = [
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY", "CODEX_API_KEY",
            "CLAUDECODE", "CLAUDE_EFFORT", "CLAUDE_PID",
        ]
        let prefixes = ["CLAUDE_CODE_", "CLAUDE_AGENT_", "CODEX_SANDBOX", "CODEX_THREAD"]
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !removed.contains(key) && !prefixes.contains { key.hasPrefix($0) }
        }
        var path = [(executable as NSString).deletingLastPathComponent]
        // codex is a `#!/usr/bin/env node` script.
        if let node = CLILocator.find("node") { path.append((node as NSString).deletingLastPathComponent) }
        path.append(environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        environment["PATH"] = path.joined(separator: ":")
        // Measured: these halve claude's startup CPU and cut its SIGTERM exit from ~0.8 s to ~10 ms.
        environment["DISABLE_AUTOUPDATER"] = "1"
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        return environment
    }

    /// A fixed empty folder, so the CLIs never see one of the user's projects.
    package static func workingDirectory() -> String {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("VoiceInput/cli-cwd", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        } catch {
            return NSTemporaryDirectory()
        }
    }
}
