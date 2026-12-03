import Foundation

private nonisolated let ghLogger = SupaLogger("Supacool.GhCLI")

private actor GhExecutableCache {
  static let shared = GhExecutableCache()

  private var cachedURL: URL?
  private var didProbe = false

  func resolvedURL() -> URL? {
    if didProbe { return cachedURL }
    didProbe = true
    let candidates = [
      "/opt/homebrew/bin/gh",
      "/usr/local/bin/gh",
      "/usr/bin/gh",
    ]
    if let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
      cachedURL = URL(fileURLWithPath: path)
    }
    return cachedURL
  }

  func invalidate() {
    cachedURL = nil
    didProbe = false
  }
}

/// Run `gh` directly via its resolved executable path to avoid spawning a
/// full interactive login shell (`zsh -l` sourcing `~/.zshrc`) on every
/// background PR poll. Falls back to `shell.runLogin` only when `gh` isn't
/// in a standard install path or direct execution fails (e.g. auth tokens
/// exported exclusively in `~/.zshrc`).
///
/// Shared by every Supacool client that shells out to `gh`
/// (`PRMonitorClient`, `SupacoolGithubPRClient`); add new `gh` callers here
/// instead of hand-rolling another spawn path.
nonisolated func runGh(shell: ShellClient, arguments: [String]) async throws -> String {
  if let ghURL = await GhExecutableCache.shared.resolvedURL() {
    if let output = try? await shell.run(ghURL, arguments, nil) {
      return output.stdout
    }
  }
  let envURL = URL(fileURLWithPath: "/usr/bin/env")
  let ghArguments = ["gh"] + arguments
  do {
    return try await shell.runLogin(envURL, ghArguments, nil, log: false).stdout
  } catch {
    await GhExecutableCache.shared.invalidate()
    ghLogger.warning("gh invocation failed: \(error.localizedDescription)")
    throw error
  }
}
