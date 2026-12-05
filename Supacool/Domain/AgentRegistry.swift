import Foundation

/// Single source of truth for the set of available `AgentType` instances.
///
/// PR 1 ships the three first-party agents only (Claude / Codex / Pi).
/// User-defined agents will plug into `userDefined` (today empty) without
/// changing any other call site.
nonisolated enum AgentRegistry {
  /// All agents, built-ins first then user-defined (sorted by display
  /// name). Used by the New Terminal sheet picker and the Settings list.
  static var allAgents: [AgentType] {
    builtins
      + userDefined.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
  }

  /// Convenience for lookups in views and tests.
  static func entry(forID id: String) -> AgentType? {
    if let builtin = builtinByID[id] { return builtin }
    return userDefined.first { $0.id == id }
  }

  /// Used by `AgentType.init(from decoder:)` to resolve a stored id back
  /// into a full struct. Unknown ids return a synthetic placeholder so a
  /// removed user-defined agent doesn't fail decode of the entire sessions
  /// file. Placeholder entries can't successfully spawn (binary stays the
  /// id) but render with their id as the display name so the user can spot
  /// them and re-add the missing config.
  static func lookupOrPlaceholder(for id: String) -> AgentType {
    if let entry = entry(forID: id) { return entry }
    return AgentType(
      id: id,
      displayName: id,
      binary: id,
      bypassPermissionsFlag: nil,
      supportsPlanMode: false,
      icon: .symbol("questionmark.circle"),
      tintColorName: "secondary",
      launchTemplate: "{binary}{flags} {prompt}",
      resumeTemplate: nil,
      resumePickerTemplate: nil,
      skillSyntax: nil,
      isBuiltin: false
    )
  }

  /// Force-unwrap accessor for the static `AgentType.claude / .codex / .pi`
  /// computed properties. Crashes only if a built-in id is misspelled in
  /// this file — caught immediately on first launch in development.
  static func builtin(id: String) -> AgentType {
    guard let entry = builtinByID[id] else {
      preconditionFailure("AgentRegistry: missing built-in id \"\(id)\"")
    }
    return entry
  }

  // MARK: - Built-ins

  private static let builtins: [AgentType] = [claudeBuiltin, codexBuiltin, piBuiltin, antigravityBuiltin]

  private static let builtinByID: [String: AgentType] = Dictionary(
    uniqueKeysWithValues: builtins.map { ($0.id, $0) }
  )

  // Icons: vendor logos bundled in supacode/Assets.xcassets. Claude and
  // Codex marks render in their native brand colors (template-rendering-
  // intent: original); the pi mark is monochrome so it template-renders
  // and picks up the agent's tintColor. Tints set below also drive chip
  // backgrounds (e.g. agentColor.opacity(0.12) in FullScreenTerminalView).
  private static let claudeBuiltin = AgentType(
    id: "claude",
    displayName: "Claude Code",
    binary: "claude",
    bypassPermissionsFlag: "--dangerously-skip-permissions",
    supportsPlanMode: true,
    remoteControlFlag: "--remote-control",
    modelFlag: "--model",
    // Stable aliases (each resolves to the latest model of its tier), not
    // dated ids — so this list doesn't rot on every model release.
    knownModels: ["fable", "opus", "sonnet", "haiku"],
    additionalDirsFlag: "--add-dir",
    icon: .asset("claude-code-mark"),
    tintColorName: "orange",
    launchTemplate: "{binary}{flags} {prompt}",
    resumeTemplate: "{binary} --resume {id}{flags}",
    resumePickerTemplate: "{binary} --resume{flags}",
    skillSyntax: AgentSkillSyntax(triggerCharacter: "/", separatesUserInvocable: true),
    isBuiltin: true
  )

  private static let codexBuiltin = AgentType(
    id: "codex",
    displayName: "Codex",
    binary: "codex",
    bypassPermissionsFlag: "--dangerously-bypass-approvals-and-sandbox",
    supportsPlanMode: false,
    modelFlag: "-m",
    // Codex has no tier aliases, so these are concrete ids and will need a
    // refresh when OpenAI ships a new codex generation. Free-form values
    // still pass through verbatim — a stale list never blocks anything.
    knownModels: ["gpt-5.1-codex-max", "gpt-5.1-codex", "gpt-5.1-codex-mini"],
    icon: .asset("codex-mark"),
    tintColorName: "indigo",
    // `--no-daemon` keeps each turn in this terminal's own process. Codex
    // 0.158+ otherwise runs turns in a shared app-server daemon, and hooks
    // run inside that daemon with the environment of whichever terminal
    // started it — so every Codex Stop reported one stale SUPACOOL_TAB_ID,
    // and review loops, busy state and resume ids never reached their tab.
    launchTemplate: "{binary} --no-daemon{flags} {prompt}",
    resumeTemplate: "{binary} resume {id} --no-daemon{flags}",
    resumePickerTemplate: "{binary} resume --no-daemon{flags}",
    skillSyntax: AgentSkillSyntax(triggerCharacter: "$", separatesUserInvocable: false),
    isBuiltin: true
  )

  // Pi (https://github.com/badlogic/pi-mono):
  // - No `--dangerously-*` flag; pi has no permission popups by design
  //   (extensions can add gates, but vanilla pi just runs).
  // - No interactive plan mode.
  // - `modelFlag` left nil: pi selects models via provider/model config and
  //   we haven't verified a launch-flag form. Wire it up once confirmed.
  // - Resume is `pi --session <id>`; picker is `pi -r`.
  // - `skillSyntax` left nil for now: pi's `/skill:name` syntax doesn't
  //   match the simple single-character trigger model the existing
  //   autocomplete popover supports. Wiring it up is a follow-up.
  private static let piBuiltin = AgentType(
    id: "pi",
    displayName: "Pi",
    binary: "pi",
    bypassPermissionsFlag: nil,
    supportsPlanMode: false,
    icon: .asset("pi-mark"),
    tintColorName: "primary",
    launchTemplate: "{binary}{flags} {prompt}",
    resumeTemplate: "{binary} --session {id}{flags}",
    resumePickerTemplate: "{binary} -r{flags}",
    skillSyntax: nil,
    isBuiltin: true
  )

  // Antigravity CLI (`agy`, Google). Flags verified against agy 1.5.15 `--help`.
  // - No static model list: `agy models` ids churn per release, so the New
  //   Terminal sheet asks `agy models` live (`AgentModelCatalog`). "Default"
  //   sends no flag so agy's own default applies.
  // - Plan mode left off: agy uses `--mode plan`, not `--permission-mode plan`.
  // - Hooks come from a Supacool-owned agy plugin (`AntigravityHooksInstaller`),
  //   installed on spawn/resume; they capture the conversation id for Resume.
  //   Without one, the picker falls back to `--continue` (most recent conversation).
  private static let antigravityBuiltin = AgentType(
    id: "antigravity",
    displayName: "Antigravity",
    binary: "agy",
    bypassPermissionsFlag: "--dangerously-skip-permissions",
    supportsPlanMode: false,
    modelFlag: "--model",
    additionalDirsFlag: "--add-dir",
    promptFlag: "-i",
    icon: .symbol("sparkles"),
    tintColorName: "blue",
    launchTemplate: "{binary}{flags} {prompt}",
    resumeTemplate: "{binary} --conversation {id}{flags}",
    resumePickerTemplate: "{binary} --continue{flags}",
    skillSyntax: nil,
    isBuiltin: true
  )

  // MARK: - User-defined

  // Stub for PR 1 — a follow-up wires this to a `@Shared` storage key.
  // Returning a static empty array keeps the lookup surface stable so
  // call sites don't have to be touched again when the storage lands.
  private static var userDefined: [AgentType] { [] }
}
