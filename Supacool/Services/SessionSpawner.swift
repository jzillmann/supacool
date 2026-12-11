import ComposableArchitecture
import Foundation

private nonisolated let sessionSpawnerLogger = SupaLogger("Supacool.SessionSpawner")

/// Shared spawn path for local (git-backed) agent sessions. Owns the
/// worktree-resolution + terminal-spawn + AgentSession construction flow
/// that used to live inline in `NewTerminalFeature.handleLocalCreate`.
///
/// Two callers today:
/// - `NewTerminalFeature.handleLocalCreate` — full-featured path with PR
///   context, rerun ownership, and user-driven branch picking.
/// - `BoardFeature.bookmarkTapped` — simpler path; bookmarks only exercise
///   `.repoRoot` and `.newBranch(auto-named)`, everything else defaults.
///
/// Validation stays at the call site. This helper trusts its request.
enum SessionSpawner {
  struct LocalRequest: Equatable, Sendable {
    let sessionID: UUID
    let repository: Repository
    let selection: WorkspaceSelection
    let agent: AgentType?
    let prompt: String
    let planMode: Bool
    let remoteControl: Bool
    /// Optional human-friendly session title passed to `--remote-control`.
    /// Sheet-local (not persisted on bookmarks/drafts); `nil` lets Claude
    /// auto-name the remote session.
    let remoteControlName: String?
    /// Model passed to the agent's model flag. `nil` = agent default.
    let model: String?
    let bypassPermissions: Bool
    let fetchOriginBeforeCreation: Bool
    let rerunOwnedWorktreeID: String?
    let pullRequestLookup: PullRequestLookupState
    let suggestedDisplayName: String?
    let removeBackingWorktreeOnDelete: Bool
  }

  /// Resolves or creates the backing worktree, spawns the terminal tab
  /// (with the agent command piped in), and returns the constructed
  /// `AgentSession`. Throws on git / terminal errors — caller converts
  /// to a user-facing validation message. `progress` receives the
  /// worktree-creation phase and output lines, for the "Starting session" card.
  @MainActor
  static func spawnLocal(
    _ request: LocalRequest,
    progress: @escaping @Sendable (String) async -> Void = { _ in }
  ) async throws -> AgentSession {
    @Dependency(GitClientDependency.self) var gitClient
    @Dependency(RepoSyncClient.self) var repoSyncClient

    let worktree = try await resolveWorktree(
      selection: request.selection,
      repository: request.repository,
      fetchOriginBeforeCreation: request.fetchOriginBeforeCreation,
      pullRequestLookup: request.pullRequestLookup,
      agentRequested: request.agent != nil,
      gitClient: gitClient,
      repoSyncClient: repoSyncClient,
      progress: progress
    )
    return try await spawnInto(
      worktree: worktree,
      request: request,
      removeBackingWorktreeOnDelete: request.removeBackingWorktreeOnDelete
    )
  }

  /// Reuse path for the worktree-conflict alert: spawn against an
  /// existing `Worktree` already on disk. Skips `resolveWorktree`
  /// because the caller (BoardFeature.worktreeConflictReuseTapped) has
  /// already picked the conflicting worktree from the alert state, and
  /// the request's original selection (`.existingBranch(name)`) no
  /// longer points at the right place. Inherits the request's
  /// `removeBackingWorktreeOnDelete` so the global "any worktree-
  /// backed card cleans up on remove" policy applies here too.
  @MainActor
  static func spawnLocalAdopting(
    request: LocalRequest,
    existingWorktree: Worktree
  ) async throws -> AgentSession {
    try await spawnInto(
      worktree: existingWorktree,
      request: request,
      removeBackingWorktreeOnDelete: request.removeBackingWorktreeOnDelete
    )
  }

  @MainActor
  private static func spawnInto(
    worktree: Worktree,
    request: LocalRequest,
    removeBackingWorktreeOnDelete: Bool
  ) async throws -> AgentSession {
    @Dependency(TerminalClient.self) var terminalClient
    @Dependency(PiSettingsClient.self) var piSettingsClient
    @Dependency(AntigravityHooksClient.self) var antigravityHooks
    @Dependency(SessionReferenceScannerClient.self) var scannerClient

    if request.agent?.id == "pi" {
      do {
        try await piSettingsClient.install()
      } catch {
        sessionSpawnerLogger.warning("Failed to auto-install Pi extension: \(error)")
      }
    }
    if request.agent?.id == AntigravityHooksInstaller.agentName {
      do {
        try await antigravityHooks.install(worktree.workingDirectory)
      } catch {
        sessionSpawnerLogger.warning("Failed to auto-install agy hooks: \(error)")
      }
    }

    @Shared(.repositorySettings(request.repository.rootURL)) var repositorySettings
    @Shared(.settingsFile) var settingsFile

    let additionalDirectories = crossWorktreeAdditionalDirectories(
      enabled: repositorySettings.allowCrossWorktreeAccess,
      repositoryRootURL: request.repository.rootURL,
      globalDefaultPath: settingsFile.global.defaultWorktreeBaseDirectoryPath,
      repositoryOverridePath: repositorySettings.worktreeBaseDirectoryPath
    )

    let input = buildInput(
      agent: request.agent,
      prompt: request.prompt,
      bypassPermissions: request.bypassPermissions,
      planMode: request.planMode,
      remoteControl: request.remoteControl,
      remoteControlName: request.remoteControlName,
      model: request.model,
      additionalDirectories: additionalDirectories
    )
    await terminalClient.send(
      .createTabWithInput(
        worktree,
        input: input,
        // Setup scripts are worktree-scoped by contract; running them
        // inside the main repo (directory-mode session, where
        // `worktree.workingDirectory == repositoryRootURL`) has blown
        // away node_modules in repos whose setup script is pnpm/yarn-
        // based. WorktreeTerminalManager has the same guard, but
        // expressing it here keeps the call site honest.
        runSetupScriptIfNew: worktree.workingDirectory.standardizedFileURL
          != worktree.repositoryRootURL.standardizedFileURL,
        id: request.sessionID
      )
    )

    let seededReferences = initialReferences(
      prompt: request.prompt,
      allowedPrefixes: parseLinearTeamKeys(repositorySettings.linearTeamKeys),
      pullRequestLookup: request.pullRequestLookup,
      scannerClient: scannerClient
    )

    return AgentSession(
      id: request.sessionID,
      repositoryID: request.repository.id,
      worktreeID: worktree.id,
      agent: request.agent,
      initialPrompt: request.prompt,
      displayName: request.suggestedDisplayName,
      removeBackingWorktreeOnDelete: removeBackingWorktreeOnDelete,
      planMode: request.planMode,
      remoteControl: request.remoteControl,
      model: request.model,
      references: seededReferences,
      referencesScannedAt: seededReferences.isEmpty ? nil : Date()
    )
  }

  // MARK: - Internals

  private static func initialReferences(
    prompt: String,
    allowedPrefixes: Set<String>,
    pullRequestLookup: PullRequestLookupState,
    scannerClient: SessionReferenceScannerClient
  ) -> [SessionReference] {
    var refs = scannerClient.scanText(prompt, allowedPrefixes)
    if case .resolved(let context) = pullRequestLookup {
      refs.append(
        .pullRequest(
          owner: context.parsed.owner,
          repo: context.parsed.repo,
          number: context.parsed.number,
          state: nil,
          title: context.metadata.title
        )
      )
    }
    return dedupeReferences(refs)
  }

  private static func dedupeReferences(_ refs: [SessionReference]) -> [SessionReference] {
    var seen = Set<String>()
    var result: [SessionReference] = []
    for ref in refs where seen.insert(ref.dedupeKey).inserted {
      result.append(ref)
    }
    return result
  }

  private static func resolveWorktree(
    selection: WorkspaceSelection,
    repository: Repository,
    fetchOriginBeforeCreation: Bool,
    pullRequestLookup: PullRequestLookupState,
    agentRequested: Bool,
    gitClient: GitClientDependency,
    repoSyncClient: RepoSyncClient,
    progress: @escaping @Sendable (String) async -> Void
  ) async throws -> Worktree {
    switch selection {
    case .newBranch(let rawName):
      return try await createWorktreeForNewBranch(
        rawName: rawName,
        repository: repository,
        fetchOriginBeforeCreation: fetchOriginBeforeCreation,
        gitClient: gitClient,
        progress: progress
      )

    case .existingBranch(let rawName):
      return try await createWorktreeForExistingBranch(
        rawName: rawName,
        repository: repository,
        fetchOriginBeforeCreation: fetchOriginBeforeCreation,
        pullRequestLookup: pullRequestLookup,
        gitClient: gitClient,
        progress: progress
      )

    case .existingWorktree(let id):
      // Identifiable on Worktree is @MainActor-isolated.
      let picked: Worktree? = await MainActor.run {
        repository.worktrees.first { $0.id == id }
      }
      guard let picked else { throw NewTerminalError.worktreeMissing }
      return picked

    case .repoRoot:
      // Pre-flight: try to fast-forward the repo root to origin/<default>
      // before we hand the terminal to the user. Conservative guards in
      // the client mean this is best-effort: explicit Main scope should
      // still spawn even when the root is dirty or off the default branch.
      let syncOutcome = await repoSyncClient.syncIfSafe(repository.rootURL)
      sessionSpawnerLogger.info(
        "Repo-root pre-flight sync for "
          + "\(repository.rootURL.path(percentEncoded: false)): \(syncOutcome)"
      )
      // Agent submissions that reach the repo root inherit whatever state
      // the root is in. Log that explicitly for traceability, but don't
      // override the user's Main selection.
      if agentRequested, let reason = nonPristineReason(syncOutcome) {
        sessionSpawnerLogger.warning(
          "Proceeding with repo-root agent spawn despite \(reason) at "
            + "\(repository.rootURL.path(percentEncoded: false))"
        )
      }
      let rootURL = repository.rootURL.standardizedFileURL
      return await MainActor.run {
        let existing = repository.worktrees.first { wt in
          wt.workingDirectory == rootURL
        }
        return existing
          ?? Worktree(
            id: rootURL.path(percentEncoded: false),
            name: repository.name,
            detail: "",
            workingDirectory: rootURL,
            repositoryRootURL: rootURL
          )
      }
    }
  }

  private static func createWorktreeForNewBranch(
    rawName: String,
    repository: Repository,
    fetchOriginBeforeCreation: Bool,
    gitClient: GitClientDependency,
    progress: @escaping @Sendable (String) async -> Void
  ) async throws -> Worktree {
    let branchName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    let baseRef = await gitClient.automaticWorktreeBaseRef(repository.rootURL) ?? "HEAD"
    if fetchOriginBeforeCreation {
      let remotes = (try? await gitClient.remoteNames(repository.rootURL)) ?? []
      if let matchedRemote = baseRef.supacoolMatchingRemote(from: remotes) {
        await progress("Fetching \(matchedRemote)…")
        do {
          try await gitClient.fetchRemote(matchedRemote, repository.rootURL)
        } catch {
          sessionSpawnerLogger.warning(
            "Pre-worktree fetch \(matchedRemote) failed for "
              + "\(repository.rootURL.path(percentEncoded: false)): \(error)"
          )
        }
      }
    }
    let baseDirectory = SupacoolPaths.worktreeBaseDirectory(
      for: repository.rootURL,
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    )
    await progress("Creating worktree…")
    // Streamed, not `createWorktree`: repo hooks (post-checkout) can block for
    // minutes, and their output is the only hint why.
    var created: Worktree?
    for try await event in gitClient.createWorktreeStream(
      branchName,
      repository.rootURL,
      baseDirectory,
      false,
      false,
      baseRef
    ) {
      switch event {
      case .outputLine(let line):
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { await progress(text) }
      case .finished(let worktree):
        created = worktree
      }
    }
    guard let created else {
      throw GitClientError.commandFailed(command: "wt sw \(branchName)", message: "Empty output")
    }
    return created
  }

  private static func createWorktreeForExistingBranch(
    rawName: String,
    repository: Repository,
    fetchOriginBeforeCreation: Bool,
    pullRequestLookup: PullRequestLookupState,
    gitClient: GitClientDependency,
    progress: @escaping @Sendable (String) async -> Void
  ) async throws -> Worktree {
    let branchName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    // PR-armed create: the PR banner pinned this branch name, so we
    // *know* it lives on the remote. Force the fetch even if the user
    // has the global setting disabled.
    let isPRArmed = NewTerminalFeature.isPRArmedExistingBranch(
      pullRequestLookup: pullRequestLookup,
      branchName: branchName
    )
    let shouldFetchRemote = fetchOriginBeforeCreation || isPRArmed
    let remotes = shouldFetchRemote
      ? ((try? await gitClient.remoteNames(repository.rootURL)) ?? [])
      : []
    if shouldFetchRemote, let firstRemote = remotes.first {
      await progress("Fetching \(firstRemote)…")
      do {
        try await gitClient.fetchRemote(firstRemote, repository.rootURL)
      } catch {
        sessionSpawnerLogger.warning(
          "Pre-worktree fetch \(firstRemote) failed for "
            + "\(repository.rootURL.path(percentEncoded: false)): \(error)"
        )
      }
    }
    // The first fetch may have failed silently (offline / auth), and
    // modern git's `worktree add` DWIM only triggers once the
    // remote-tracking ref is present. If the local branch still doesn't
    // resolve, do a targeted refspec fetch that creates the local
    // branch directly.
    let localBranchPresent =
      (try? await gitClient.branchExists(branchName, repository.rootURL)) ?? false
    if !localBranchPresent {
      let resolvedRemotes: [String]
      if remotes.isEmpty {
        resolvedRemotes = (try? await gitClient.remoteNames(repository.rootURL)) ?? []
      } else {
        resolvedRemotes = remotes
      }
      guard let firstRemote = resolvedRemotes.first else {
        throw NewTerminalError.branchNotFoundAfterFetch(name: branchName)
      }
      do {
        try await gitClient.fetchBranchRefspec(
          branchName,
          firstRemote,
          repository.rootURL
        )
      } catch {
        sessionSpawnerLogger.warning(
          "Refspec fetch \(firstRemote) \(branchName):\(branchName) failed for "
            + "\(repository.rootURL.path(percentEncoded: false)): \(error)"
        )
        throw NewTerminalError.branchNotFoundAfterFetch(name: branchName)
      }
    }
    let baseDirectory = SupacoolPaths.worktreeBaseDirectory(
      for: repository.rootURL,
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    )
    let targetURL = baseDirectory
      .appending(path: branchName, directoryHint: .isDirectory)
      .standardizedFileURL
    // Preflight: `git worktree add <path> <branch>` rejects with a
    // cryptic "already used by worktree at …" when the branch is
    // checked out anywhere else. Surface that as a structured error so
    // BoardFeature can offer Reuse / Delete & recreate instead of
    // dumping the raw git stderr on the user. Best-effort — if listing
    // fails, fall through and let the create attempt produce its own
    // error.
    if let existingWorktrees = try? await gitClient.worktrees(repository.rootURL),
      let conflicting = existingWorktrees.first(where: { worktree in
        worktree.branch == branchName
          && worktree.workingDirectory.standardizedFileURL != targetURL
      })
    {
      throw NewTerminalError.branchAlreadyCheckedOut(
        branch: branchName,
        existing: conflicting
      )
    }
    // Common rerun gotcha: the previous session's worktree directory is
    // still on disk (git's record was dropped, or supacode's repo cache
    // hasn't refreshed yet). If the path looks like a live git worktree,
    // adopt it instead of failing.
    if let adopted = NewTerminalFeature.adoptExistingWorktreeDirectory(
      branchName: branchName,
      baseDirectory: baseDirectory,
      repoRootURL: repository.rootURL
    ) {
      return adopted
    }
    // shortcut: plain `git worktree add`, so no hook output reaches the card;
    // stream it like the new-branch path if long waits show up here too.
    await progress("Creating worktree…")
    return try await gitClient.createWorktreeForExistingBranch(
      branchName,
      repository.rootURL,
      baseDirectory
    )
  }

  /// Translate a `RepoSyncOutcome` into a short human-readable reason for
  /// repo-root agent-spawn logs, or nil when the outcome is uninteresting.
  /// Dirty and off-default roots are worth logging because the agent will
  /// inherit that state. Fetch failures, missing default branch, and
  /// non-fast-forwardable divergence are informational — the working copy
  /// is still usable.
  nonisolated static func nonPristineReason(_ outcome: RepoSyncOutcome) -> String? {
    switch outcome {
    case .skippedDirtyTree:
      return "working tree has uncommitted changes"
    case .skippedNotOnDefaultBranch(let currentBranch, let defaultBranch):
      return "checked out on '\(currentBranch)' instead of '\(defaultBranch)'"
    case .synced, .skippedNoDefaultBranch, .skippedFetchFailed,
      .skippedFastForwardNotPossible, .failedUnknown:
      return nil
    }
  }

  private static func buildInput(
    agent: AgentType?,
    prompt: String,
    bypassPermissions: Bool,
    planMode: Bool,
    remoteControl: Bool,
    remoteControlName: String?,
    model: String?,
    additionalDirectories: [String]
  ) -> String {
    switch (agent, prompt.isEmpty) {
    case (let agent?, false):
      return agent.command(
        prompt: prompt,
        bypassPermissions: bypassPermissions,
        planMode: planMode,
        remoteControl: remoteControl,
        remoteControlName: remoteControlName,
        model: model,
        additionalDirectories: additionalDirectories
      ) + "\r"
    case (let agent?, true):
      return agent.commandWithoutPrompt(
        bypassPermissions: bypassPermissions,
        planMode: planMode,
        remoteControl: remoteControl,
        remoteControlName: remoteControlName,
        model: model,
        additionalDirectories: additionalDirectories
      ) + "\r"
    case (nil, false):
      return prompt + "\r"
    case (nil, true):
      return ""
    }
  }

  /// Extra allowed working directories handed to the agent at launch when
  /// cross-worktree access is enabled for the repo. Returns the worktrees'
  /// shared parent (`~/.supacool/repos/<repo>/` by default), which
  /// transitively covers every sibling worktree — so the agent can `cd`
  /// into any of them without Claude resetting the shell cwd back to the
  /// launch dir. Empty when the setting is off (the common single-ticket
  /// case), so plain sessions stay tightly scoped to their own worktree.
  static func crossWorktreeAdditionalDirectories(
    enabled: Bool,
    repositoryRootURL: URL,
    globalDefaultPath: String?,
    repositoryOverridePath: String?
  ) -> [String] {
    guard enabled else { return [] }
    let baseDirectory = SupacoolPaths.worktreeBaseDirectory(
      for: repositoryRootURL,
      globalDefaultPath: globalDefaultPath,
      repositoryOverridePath: repositoryOverridePath
    )
    return [baseDirectory.path(percentEncoded: false)]
  }
}
