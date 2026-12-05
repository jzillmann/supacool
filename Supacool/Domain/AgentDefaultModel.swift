import Foundation

/// Resolves the *saved default model* an agent CLI uses when Supacool launches
/// it with no explicit `--model` flag — i.e. when the New Terminal "Model"
/// picker is left on "Default". Surfacing this (e.g. "Default (opus[1m])") makes
/// a session that would silently inherit an expensive saved default visible
/// before launch, instead of only discovering it after the credits are gone.
///
/// Reads the agent's own on-disk config, so it reflects whatever the user last
/// set via the CLI (for Claude Code, an in-session `/model <name>` persists to
/// `~/.claude/settings.json`). Returns `nil` when there's no discoverable
/// default — config missing, key absent/`null`, or an agent whose config we
/// don't parse yet — and the picker falls back to a plain "Default" label.
enum AgentDefaultModel {
  static func resolve(for agent: AgentType) async -> String? {
    switch agent.id {
    case "claude": return readClaudeDefault()
    default: return nil
    }
  }

  /// `~/.claude/settings.json` → top-level `"model"` string (stable aliases like
  /// `opus[1m]` / `sonnet` / `fable`, or a dated id). Absent, `null`, or empty → nil.
  private static func readClaudeDefault() -> String? {
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appending(path: ".claude/settings.json", directoryHint: .notDirectory)
    guard
      let data = try? Data(contentsOf: url),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let model = json["model"] as? String,
      !model.isEmpty
    else { return nil }
    return model
  }
}

/// Model ids an agent CLI offers *right now*, for agents whose ids churn too
/// fast for a static `knownModels` list. Antigravity (`agy models`) prints
/// `<id>\t<display name>` rows; Supacool runs it through the login shell so the
/// GUI app finds `agy` on the user's PATH. Any failure → `[]` (picker shows
/// just "Default", the old behaviour).
enum AgentModelCatalog {
  static func discover(for agent: AgentType, shell: ShellClient = .liveValue) async -> [String] {
    guard agent.id == "antigravity" else { return [] }
    let envURL = URL(fileURLWithPath: "/usr/bin/env")
    guard
      let output = try? await shell.runLogin(envURL, [agent.binary, "models"], nil, log: false),
      output.exitCode == 0
    else { return [] }
    return parseAgyModels(output.stdout)
  }

  /// Keeps the id column of tab-separated rows; drops banner lines like
  /// "Fetching available models...".
  static func parseAgyModels(_ stdout: String) -> [String] {
    stdout.split(whereSeparator: \.isNewline).compactMap { line in
      let columns = line.split(separator: "\t", maxSplits: 1)
      guard columns.count == 2 else { return nil }
      let id = columns[0].trimmingCharacters(in: .whitespaces)
      return id.isEmpty ? nil : id
    }
  }
}
