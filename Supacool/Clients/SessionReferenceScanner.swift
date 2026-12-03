import ComposableArchitecture
import Foundation

/// Extracts ticket IDs (e.g. `CEN-1234`), GitHub PR URLs and Claude artifact
/// URLs from a Claude Code session's native transcript file, so the board
/// card can surface them as clickable chips.
///
/// The Claude transcript lives at `~/.claude/projects/<hashed>/<session-id>.jsonl`
/// where `<hashed>` is the session's CWD with `/` replaced by `-`. Supacool
/// also scans its own terminal transcript so Codex/raw sessions can surface
/// references beyond the initial prompt.
struct SessionReferenceScannerClient: Sendable {
  /// Read the JSONL and pull out every unique ticket/PR reference from user
  /// and assistant messages, plus the PRs the session itself opened.
  /// `allowedPrefixes` scopes ticket matches to a repo's Linear team keys
  /// (empty = match any uppercase prefix). Returns an empty scan if the file
  /// doesn't exist.
  var scan:
    @Sendable (_ cwdPath: String, _ agentNativeSessionID: String, _ allowedPrefixes: Set<String>) async
      -> SessionReferenceScan
  /// One-shot regex pass over a plain string (e.g. `session.initialPrompt`),
  /// scoped to `allowedPrefixes`.
  var scanText: @Sendable (_ text: String, _ allowedPrefixes: Set<String>) -> [SessionReference]
  /// Read Supacool's own terminal transcript JSONL and scan user input /
  /// rendered output deltas, scoped to `allowedPrefixes`. This catches Codex
  /// and raw terminal text that never lands in Claude Code's native transcript.
  var scanTerminalTranscript: @Sendable (_ tabID: UUID, _ allowedPrefixes: Set<String>) async -> [SessionReference]
}

extension SessionReferenceScannerClient: DependencyKey {
  static let liveValue = Self(
    scan: { cwdPath, agentNativeSessionID, allowedPrefixes in
      guard !agentNativeSessionID.isEmpty,
        let url = SessionReferenceScannerLive.locateJSONLURL(
          cwdPath: cwdPath,
          agentNativeSessionID: agentNativeSessionID
        )
      else { return SessionReferenceScan() }
      return await SessionReferenceScanCache.shared.scanClaudeJSONL(at: url, allowedPrefixes: allowedPrefixes)
    },
    scanText: { text, allowedPrefixes in
      SessionReferenceScannerLive.scanText(text, allowedPrefixes: allowedPrefixes)
    },
    scanTerminalTranscript: { tabID, allowedPrefixes in
      guard let url = TranscriptReader.transcriptURL(rawTabID: tabID) else { return [] }
      return await SessionReferenceScanCache.shared.scanTerminalTranscript(at: url, allowedPrefixes: allowedPrefixes)
    }
  )

  static let testValue = Self(
    scan: { _, _, _ in SessionReferenceScan() },
    scanText: { _, _ in [] },
    scanTerminalTranscript: { _, _ in [] }
  )
}

extension DependencyValues {
  var sessionReferenceScannerClient: SessionReferenceScannerClient {
    get { self[SessionReferenceScannerClient.self] }
    set { self[SessionReferenceScannerClient.self] = newValue }
  }
}

/// What one transcript scan found.
nonisolated struct SessionReferenceScan: Equatable, Sendable {
  var references: [SessionReference] = []
  /// Dedupe keys of the PRs this session opened itself: a `gh pr create`
  /// (or a create-pull-request tool) call whose result printed the PR URL.
  /// Feeds `PullRequestOwnershipMarks.created`.
  var createdPullRequestKeys: Set<String> = []
}

// MARK: - Live implementation

private nonisolated let scannerLogger = SupaLogger("Supacool.SessionReferenceScanner")

nonisolated enum SessionReferenceScannerLive {
  /// Claude Code's project-path hash: replace `/`, `.`, and `_` with `-`.
  /// E.g. `/Users/jz/.supacool/repos/centrum_backend/foo`
  ///   →  `-Users-jz--supacool-repos-centrum-backend-foo`.
  /// Sampled from `~/.claude/projects/` — Claude Code transforms every
  /// path separator, dot, and underscore into a dash. We learned this
  /// the loud way when no PR ever got captured for sessions whose cwd
  /// contained `.supacool/` or a `snake_case` repo name.
  static func hashProjectPath(_ path: String) -> String {
    String(path.map { "/._".contains($0) ? Character("-") : $0 })
  }

  /// Absolute path to the JSONL transcript file (best guess from the
  /// hash). Use `locateJSONLURL` for runtime reads — it falls back to a
  /// `<sessionID>.jsonl` search when the hash misses.
  static func jsonlURL(cwdPath: String, agentNativeSessionID: String) -> URL {
    let home = SupacoolPaths.spawnedProcessHomeDirectory
    let hashed = hashProjectPath(cwdPath)
    return
      home
      .appending(path: ".claude", directoryHint: .isDirectory)
      .appending(path: "projects", directoryHint: .isDirectory)
      .appending(path: hashed, directoryHint: .isDirectory)
      .appending(path: "\(agentNativeSessionID).jsonl", directoryHint: .notDirectory)
  }

  /// Resolve the on-disk JSONL for a session, falling back to a directory
  /// scan when the hashed path doesn't exist. `agentNativeSessionID` is
  /// globally unique, so finding `<id>.jsonl` anywhere under
  /// `~/.claude/projects/` is safe — and it keeps PR capture working if
  /// Claude Code's path-hashing rules drift again.
  static func locateJSONLURL(cwdPath: String, agentNativeSessionID: String) -> URL? {
    let direct = jsonlURL(cwdPath: cwdPath, agentNativeSessionID: agentNativeSessionID)
    let fm = FileManager.default
    if fm.fileExists(atPath: direct.path) { return direct }
    let projectsRoot = SupacoolPaths.spawnedProcessHomeDirectory
      .appending(path: ".claude", directoryHint: .isDirectory)
      .appending(path: "projects", directoryHint: .isDirectory)
    guard
      let projectDirs = try? fm.contentsOfDirectory(
        at: projectsRoot, includingPropertiesForKeys: nil
      )
    else { return nil }
    let targetName = "\(agentNativeSessionID).jsonl"
    for dir in projectDirs {
      let candidate = dir.appending(path: targetName, directoryHint: .notDirectory)
      if fm.fileExists(atPath: candidate.path) {
        scannerLogger.info(
          "Recovered JSONL via fallback scan: \(candidate.path) (hash miss for \(cwdPath))"
        )
        return candidate
      }
    }
    return nil
  }

  static func scan(
    cwdPath: String,
    agentNativeSessionID: String,
    allowedPrefixes: Set<String> = []
  ) -> SessionReferenceScan {
    guard !agentNativeSessionID.isEmpty else { return SessionReferenceScan() }
    guard
      let url = locateJSONLURL(cwdPath: cwdPath, agentNativeSessionID: agentNativeSessionID)
    else { return SessionReferenceScan() }
    guard let data = try? Data(contentsOf: url) else {
      return SessionReferenceScan()
    }
    guard let content = String(data: data, encoding: .utf8) else {
      scannerLogger.warning("JSONL was not UTF-8: \(url.path)")
      return SessionReferenceScan()
    }
    return scanJSONLDetailed(content, allowedPrefixes: allowedPrefixes)
  }

  /// Parse a JSONL blob, extract message text, run reference regexes,
  /// dedupe by canonical key.
  ///
  /// Signal-vs-noise mirrors `scanTranscriptEntries`: text the user typed and
  /// prose the assistant wrote are high-signal — a single occurrence is kept.
  /// `tool_result` blocks are the noisy source: one `git log`, Linear-list, or
  /// grep dump can drop dozens of incidental ticket ids into a transcript, and
  /// because `_referencesScanned` merges cumulatively those phantom chips
  /// persist forever. So a ref that only ever appears in tool output must recur
  /// across **≥ 2 messages** to count — a real focus comes back in
  /// conversation; a one-shot in a tool dump does not.
  static func scanJSONL(_ jsonl: String, allowedPrefixes: Set<String> = []) -> [SessionReference] {
    scanJSONLDetailed(jsonl, allowedPrefixes: allowedPrefixes).references
  }

  /// `scanJSONL` plus creation detection in the same pass.
  ///
  /// A PR counts as *created here* when an assistant `tool_use` that opens a
  /// PR (`isPullRequestCreation`) is answered by a `tool_result` — matched on
  /// `tool_use_id` — that prints the PR URL. `gh pr create` prints exactly
  /// that URL on success, so the pairing is precise: a session that merely
  /// reads or pastes the link never matches.
  static func scanJSONLDetailed(_ jsonl: String, allowedPrefixes: Set<String> = []) -> SessionReferenceScan {
    var accumulator = ClaudeJSONLReferenceAccumulator(allowedPrefixes: allowedPrefixes)
    for line in jsonl.split(whereSeparator: \.isNewline) {
      accumulator.consume(line: Data(line.utf8))
    }
    return accumulator.scan
  }

  /// Ids of the `tool_use` blocks in `content` that open a pull request.
  static func pullRequestCreationToolUseIDs(in content: Any?) -> Set<String> {
    guard let blocks = content as? [Any] else { return [] }
    var ids = Set<String>()
    for block in blocks {
      guard let dict = block as? [String: Any], dict["type"] as? String == "tool_use",
        let id = dict["id"] as? String
      else { continue }
      if isPullRequestCreation(toolName: dict["name"] as? String, input: dict["input"]) {
        ids.insert(id)
      }
    }
    return ids
  }

  /// True for a tool call that opens a PR: a shell command running
  /// `gh pr create`, or a GitHub MCP tool named like `create_pull_request`.
  static func isPullRequestCreation(toolName: String?, input: Any?) -> Bool {
    let name = (toolName ?? "").lowercased()
    if name.contains("create_pull_request") || name.contains("createpullrequest") { return true }
    guard let input = input as? [String: Any], let command = input["command"] as? String else {
      return false
    }
    return command.contains(/\bgh\s+pr\s+create\b/)
  }

  /// PR references printed by the `tool_result` blocks in `content` that
  /// answer one of `toolUseIDs`.
  static func pullRequestsCreated(in content: Any?, byToolUseIDs toolUseIDs: Set<String>) -> [SessionReference] {
    guard !toolUseIDs.isEmpty, let blocks = content as? [Any] else { return [] }
    var refs: [SessionReference] = []
    for block in blocks {
      guard let dict = block as? [String: Any], dict["type"] as? String == "tool_result",
        let id = dict["tool_use_id"] as? String, toolUseIDs.contains(id)
      else { continue }
      if dict["is_error"] as? Bool == true { continue }
      refs += scanText(extractText(from: dict["content"])).filter(\.isPullRequestReference)
    }
    return refs
  }

  /// Split a message's content into high-signal text (what the user typed and
  /// the prose the assistant wrote) and low-signal `tool_result` text (command
  /// / tool output dumps). `thinking` (Claude's internal monologue) and
  /// `tool_use` (noisy tool invocations) are skipped entirely.
  static func partitionText(from content: Any?) -> (highSignal: String, toolResult: String) {
    // A plain string is a real user turn — always high-signal.
    if let str = content as? String { return (str, "") }
    guard let blocks = content as? [Any] else { return ("", "") }
    var high: [String] = []
    var tool: [String] = []
    for block in blocks {
      guard let dict = block as? [String: Any] else { continue }
      switch dict["type"] as? String {
      case "text":
        if let t = dict["text"] as? String { high.append(t) }
      case "tool_result":
        // Everything nested under a tool result is low-signal output.
        tool.append(extractText(from: dict["content"]))
      default:
        continue
      }
    }
    return (high.joined(separator: "\n"), tool.joined(separator: "\n"))
  }

  /// Recursively pull out `text` and `tool_result` content from a content
  /// value, skipping `thinking` and `tool_use`. Used for nested tool-result
  /// payloads where the high/low-signal split no longer matters (the caller
  /// has already classified the whole subtree as one or the other).
  static func extractText(from content: Any?) -> String {
    if let str = content as? String { return str }
    guard let blocks = content as? [Any] else { return "" }
    var parts: [String] = []
    for block in blocks {
      guard let dict = block as? [String: Any] else { continue }
      let blockType = dict["type"] as? String
      switch blockType {
      case "text":
        if let t = dict["text"] as? String { parts.append(t) }
      case "tool_result":
        // Nested content — recurse.
        parts.append(extractText(from: dict["content"]))
      default:
        continue
      }
    }
    return parts.joined(separator: "\n")
  }

  /// Scan Supacool's agent-agnostic terminal transcript for references.
  static func scanTerminalTranscript(
    tabID: UUID,
    allowedPrefixes: Set<String> = []
  ) -> [SessionReference] {
    scanTranscriptEntries(
      TranscriptReader.loadEntries(rawTabID: tabID),
      allowedPrefixes: allowedPrefixes
    )
  }

  /// Pure transcript-entry scanner so tests can cover terminal-text
  /// extraction without touching the user's Application Support folder.
  ///
  /// Signal-vs-noise: `input` and `hookEvent` are high-signal — the user
  /// typed a ticket id, or the agent emitted it as a notification. Any
  /// match there is kept. `outputTurn.delta` is the noisiest source — a
  /// single `git log --grep='CEN-'` dump or a grep across the codebase
  /// can drop dozens of incidental ids on screen, and `TranscriptDelta`'s
  /// scrollback-trim fallback re-emits whole buffers, so chips keep
  /// accumulating over a long session. Require **≥ 2 distinct outputTurns**
  /// for an output-only reference: a real focus comes back in conversation;
  /// a one-shot in a tool dump does not.
  static func scanTranscriptEntries(
    _ entries: [TranscriptEntry],
    allowedPrefixes: Set<String> = []
  ) -> [SessionReference] {
    var accumulator = TerminalTranscriptReferenceAccumulator(allowedPrefixes: allowedPrefixes)
    for entry in entries {
      accumulator.consume(entry)
    }
    return accumulator.references
  }

  // Pre-compiled NSRegularExpression instances (Sendable & thread-safe) so
  // `scanText` never recompiles regexes on every transcript line.
  private static let ticketRegex = try? NSRegularExpression(
    pattern: #"\b([A-Z][A-Z0-9]{1,9}-\d+)\b"#
  )
  private static let prURLRegex = try? NSRegularExpression(
    pattern: #"https://github\.com/([\w.-]+)/([\w.-]+)/pull/(\d+)"#
  )
  private static let artifactURLRegex = try? NSRegularExpression(
    pattern: #"https://claude\.ai/(code/)?artifact/([A-Za-z0-9-]+)"#
  )

  /// Single-pass regex extraction from plain text. `allowedPrefixes` scopes
  /// ticket matches to a repo's Linear team keys (sourced from
  /// `RepositorySettings.linearTeamKeys`); an empty set matches any uppercase
  /// prefix.
  static func scanText(_ text: String, allowedPrefixes: Set<String> = []) -> [SessionReference] {
    guard !text.isEmpty else { return [] }
    let hasDash = text.contains("-")
    let hasGithub = text.contains("github.com/")
    let hasClaude = text.contains("claude.ai/")
    guard hasDash || hasGithub || hasClaude else { return [] }

    var seen = Set<String>()
    var results: [SessionReference] = []
    let nsText = text as NSString
    let fullRange = NSRange(location: 0, length: nsText.length)

    if hasDash, let ticketRegex {
      for match in ticketRegex.matches(in: text, range: fullRange) {
        let id = nsText.substring(with: match.range(at: 1))
        if !allowedPrefixes.isEmpty {
          let prefix = id.split(separator: "-").first.map(String.init) ?? ""
          guard allowedPrefixes.contains(prefix) else { continue }
        }
        let ref = SessionReference.ticket(id: id)
        if seen.insert(ref.dedupeKey).inserted {
          results.append(ref)
        }
      }
    }

    if hasGithub, let prURLRegex {
      for match in prURLRegex.matches(in: text, range: fullRange) {
        let owner = nsText.substring(with: match.range(at: 1))
        let repo = SessionReference.normalizedRepositoryName(nsText.substring(with: match.range(at: 2)))
        guard let number = Int(nsText.substring(with: match.range(at: 3))) else { continue }
        let ref = SessionReference.pullRequest(
          owner: owner, repo: repo, number: number, state: nil, title: nil
        )
        if seen.insert(ref.dedupeKey).inserted {
          results.append(ref)
        }
      }
    }

    if hasClaude, let artifactURLRegex {
      for match in artifactURLRegex.matches(in: text, range: fullRange) {
        let isCode = match.range(at: 1).location != NSNotFound
        let id = nsText.substring(with: match.range(at: 2))
        let ref = SessionReference.artifact(id: id, isCode: isCode)
        if seen.insert(ref.dedupeKey).inserted {
          results.append(ref)
        }
      }
    }

    return results
  }

}
