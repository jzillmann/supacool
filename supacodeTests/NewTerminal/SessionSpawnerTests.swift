import ConcurrencyExtras
import Dependencies
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import Sharing
import Testing

@testable import Supacool

/// Direct exercises against `SessionSpawner.spawnLocal` — the worktree-
/// resolution + terminal-spawn + AgentSession-construction path that
/// used to be inline in `NewTerminalFeature.handleLocalCreate`.
@MainActor
struct SessionSpawnerTests {
  // MARK: - Command construction

  @Test(.dependencies) func repoRootClaudeSpawnsWithBypassFlag() async throws {
    let request = Self.makeRequest(
      selection: .repoRoot,
      agent: .claude,
      prompt: "Summarize the README"
    )
    let spawnedInput = LockIsolated<String?>(nil)
    try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, let input, _, _) = command {
          spawnedInput.setValue(input)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(spawnedInput.value == "claude --dangerously-skip-permissions 'Summarize the README'\r")
  }

  @Test(.dependencies) func codexAgentSpawnsWithCodexBinary() async throws {
    let request = Self.makeRequest(
      selection: .repoRoot,
      agent: .codex,
      prompt: "List the tests"
    )
    let spawnedInput = LockIsolated<String?>(nil)
    try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, let input, _, _) = command {
          spawnedInput.setValue(input)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(spawnedInput.value == "codex --no-daemon --dangerously-bypass-approvals-and-sandbox 'List the tests'\r")
  }

  @Test(.dependencies) func piAgentAutoInstallsExtensionBeforeSpawn() async throws {
    let request = Self.makeRequest(
      selection: .repoRoot,
      agent: .pi,
      prompt: "List the tests"
    )
    let events = LockIsolated<[String]>([])
    try await withDependencies {
      $0[PiSettingsClient.self].install = {
        events.withValue { $0.append("installPi") }
      }
      $0.terminalClient.send = { command in
        if case .createTabWithInput = command {
          events.withValue { $0.append("spawn") }
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(events.value == ["installPi", "spawn"])
  }

  @Test(.dependencies) func claudePlanModeSpawnsWithoutBypassFlag() async throws {
    let request = Self.makeRequest(
      selection: .repoRoot,
      agent: .claude,
      prompt: "Plan the refactor",
      planMode: true,
      bypassPermissions: true
    )
    let spawnedInput = LockIsolated<String?>(nil)
    try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, let input, _, _) = command {
          spawnedInput.setValue(input)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(spawnedInput.value == "claude --permission-mode plan 'Plan the refactor'\r")
  }

  @Test(.dependencies) func claudeRemoteControlSpawnsWithFlagAndNameAndMarksSession() async throws {
    let request = Self.makeRequest(
      selection: .repoRoot,
      agent: .claude,
      prompt: "Pair from my phone",
      remoteControl: true,
      remoteControlName: "Couch",
      bypassPermissions: true
    )
    let spawnedInput = LockIsolated<String?>(nil)
    let session = try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, let input, _, _) = command {
          spawnedInput.setValue(input)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      try await SessionSpawner.spawnLocal(request)
    }
    #expect(
      spawnedInput.value
        == "claude --dangerously-skip-permissions --remote-control='Couch' 'Pair from my phone'\r"
    )
    // The flag is persisted on the session so rerun re-arms it.
    #expect(session.remoteControl == true)
  }

  // MARK: - Cross-worktree access (--add-dir)

  @Test(.dependencies) func claudeSpawnsWithAddDirWhenCrossWorktreeAccessEnabled() async throws {
    let repoURL = URL(fileURLWithPath: "/tmp/repo")
    let request = Self.makeRequest(selection: .repoRoot, agent: .claude, prompt: "Triage CI")
    let spawnedInput = LockIsolated<String?>(nil)
    let expectedBase = SupacoolPaths.worktreeBaseDirectory(
      for: repoURL,
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    ).path(percentEncoded: false)
    @Shared(.repositorySettings(repoURL)) var repositorySettings
    $repositorySettings.withLock { $0.allowCrossWorktreeAccess = true }
    try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, let input, _, _) = command {
          spawnedInput.setValue(input)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(
      spawnedInput.value
        == "claude --dangerously-skip-permissions --add-dir '\(expectedBase)' 'Triage CI'\r"
    )
  }

  @Test func crossWorktreeAdditionalDirectoriesEmptyWhenDisabled() {
    let dirs = SessionSpawner.crossWorktreeAdditionalDirectories(
      enabled: false,
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"),
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    )
    #expect(dirs.isEmpty)
  }

  @Test func crossWorktreeAdditionalDirectoriesReturnsWorktreeParentWhenEnabled() {
    let repoURL = URL(fileURLWithPath: "/tmp/repo")
    let dirs = SessionSpawner.crossWorktreeAdditionalDirectories(
      enabled: true,
      repositoryRootURL: repoURL,
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    )
    let expected = SupacoolPaths.worktreeBaseDirectory(
      for: repoURL,
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    ).path(percentEncoded: false)
    #expect(dirs == [expected])
  }

  // MARK: - Setup script flag

  @Test(.dependencies) func runSetupScriptIsTrueForWorktreeMode() async throws {
    let worktree = Worktree(
      id: "/tmp/repo/wt-x",
      name: "wt-x",
      detail: "",
      workingDirectory: URL(fileURLWithPath: "/tmp/repo/wt-x"),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")
    )
    let repository = Self.makeRepository(worktrees: [worktree])
    let request = Self.makeRequest(
      repository: repository,
      selection: .existingWorktree(id: worktree.id),
      prompt: "Do the thing"
    )
    let runSetup = LockIsolated<Bool?>(nil)
    try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, _, let runSetupScriptIfNew, _) = command {
          runSetup.setValue(runSetupScriptIfNew)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(runSetup.value == true)
  }

  @Test(.dependencies) func runSetupScriptIsFalseForRepoRoot() async throws {
    let request = Self.makeRequest(selection: .repoRoot, prompt: "Do the thing")
    let runSetup = LockIsolated<Bool?>(nil)
    try await withDependencies {
      $0.terminalClient.send = { command in
        if case .createTabWithInput(_, _, let runSetupScriptIfNew, _) = command {
          runSetup.setValue(runSetupScriptIfNew)
        }
      }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(runSetup.value == false)
  }

  // MARK: - Pre-worktree origin fetch

  @Test(.dependencies) func newBranchFetchesOriginWhenEnabled() async throws {
    let request = Self.makeRequest(
      selection: .newBranch(name: "feat/x"),
      prompt: "Do the thing",
      fetchOriginBeforeCreation: true
    )
    let events = LockIsolated<[String]>([])
    try await withDependencies {
      $0.gitClient.automaticWorktreeBaseRef = { _ in "origin/main" }
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { remote, _ in
        events.withValue { $0.append("fetch:\(remote)") }
      }
      $0.gitClient.createWorktreeStream = { name, repoRoot, _, _, _, baseRef in
        events.withValue { $0.append("createWorktree:\(name):\(baseRef)") }
        return Self.worktreeStream(
          name: name,
          repoRoot: repoRoot,
          lines: ["devlock: waiting for another build to finish (30s)…", "  "]
        )
      }
      $0.terminalClient.send = { _ in }
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request) { line in
        events.withValue { $0.append("progress:\(line)") }
      }
    }
    #expect(
      events.value == [
        "progress:Fetching origin…",
        "fetch:origin",
        "progress:Creating worktree…",
        "createWorktree:feat/x:origin/main",
        "progress:devlock: waiting for another build to finish (30s)…",
      ]
    )
  }

  @Test(.dependencies) func newBranchSkipsFetchWhenDisabled() async throws {
    let request = Self.makeRequest(
      selection: .newBranch(name: "feat/x"),
      prompt: "Do the thing",
      fetchOriginBeforeCreation: false
    )
    let fetchCalls = LockIsolated<Int>(0)
    try await withDependencies {
      $0.gitClient.automaticWorktreeBaseRef = { _ in "origin/main" }
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { _, _ in
        fetchCalls.withValue { $0 += 1 }
      }
      $0.gitClient.createWorktreeStream = { name, repoRoot, _, _, _, _ in
        Self.worktreeStream(name: name, repoRoot: repoRoot)
      }
      $0.terminalClient.send = { _ in }
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(fetchCalls.value == 0)
  }

  @Test(.dependencies) func newBranchFetchFailureDoesNotBlockCreation() async throws {
    struct FetchFailure: Error {}
    let request = Self.makeRequest(
      selection: .newBranch(name: "feat/x"),
      prompt: "Do the thing",
      fetchOriginBeforeCreation: true
    )
    let createWorktreeRan = LockIsolated<Bool>(false)
    try await withDependencies {
      $0.gitClient.automaticWorktreeBaseRef = { _ in "origin/main" }
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { _, _ in throw FetchFailure() }
      $0.gitClient.createWorktreeStream = { name, repoRoot, _, _, _, _ in
        createWorktreeRan.withValue { $0 = true }
        return Self.worktreeStream(name: name, repoRoot: repoRoot)
      }
      $0.terminalClient.send = { _ in }
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(createWorktreeRan.value == true)
  }

  // MARK: - Reference seeding

  @Test(.dependencies) func spawnSeedsPromptAndPullRequestReferences() async throws {
    let prContext = PullRequestContext(
      parsed: ParsedPullRequestURL(
        url: "https://github.com/acme/widgets/pull/2349",
        owner: "acme",
        repo: "widgets",
        number: 2349
      ),
      metadata: SupacoolPRMetadata(
        title: "refactor",
        headRefName: "refactor/overview-card-consistency",
        baseRefName: "main",
        headRepositoryOwner: "acme",
        state: "OPEN",
        isDraft: false
      ),
      matchedRepositoryID: "/tmp/repo",
      isFork: false
    )
    let request = Self.makeRequest(
      selection: .repoRoot,
      prompt: "Fix CEN-123",
      pullRequestLookup: .resolved(prContext)
    )

    let session = try await withDependencies {
      $0[SessionReferenceScannerClient.self].scanText = { text, _ in
        text.contains("CEN-123") ? [.ticket(id: "CEN-123")] : []
      }
      $0.terminalClient.send = { _ in }
      $0.repoSync = RepoSyncClient(syncIfSafe: { _ in .skippedDirtyTree })
    } operation: {
      try await SessionSpawner.spawnLocal(request)
    }

    #expect(
      session.references == [
        .ticket(id: "CEN-123"),
        .pullRequest(owner: "acme", repo: "widgets", number: 2349, state: nil, title: "refactor"),
      ]
    )
    #expect(session.referencesScannedAt != nil)
  }

  // MARK: - PR-armed existing-branch flow

  @Test(.dependencies) func prArmedExistingBranchFetchesRefspecThenWorktreeAdds() async throws {
    let branchName = "refactor/overview-card-consistency"
    let prContext = PullRequestContext(
      parsed: ParsedPullRequestURL(
        url: "https://github.com/acme/widgets/pull/2349",
        owner: "acme",
        repo: "widgets",
        number: 2349
      ),
      metadata: SupacoolPRMetadata(
        title: "refactor",
        headRefName: branchName,
        baseRefName: "main",
        headRepositoryOwner: "acme",
        state: "OPEN",
        isDraft: false
      ),
      matchedRepositoryID: "/tmp/repo",
      isFork: false
    )
    let request = Self.makeRequest(
      selection: .existingBranch(name: branchName),
      prompt: "Analyze PR",
      // Deliberately OFF — PR-armed path must force-fetch anyway.
      fetchOriginBeforeCreation: false,
      pullRequestLookup: .resolved(prContext)
    )
    let events = LockIsolated<[String]>([])
    try await withDependencies {
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { remote, _ in
        events.withValue { $0.append("fetchRemote:\(remote)") }
      }
      $0.gitClient.branchExists = { name, _ in
        events.withValue { $0.append("branchExists:\(name)") }
        return false
      }
      $0.gitClient.fetchBranchRefspec = { name, remote, _ in
        events.withValue { $0.append("fetchRefspec:\(remote):\(name)") }
      }
      $0.gitClient.createWorktreeForExistingBranch = { name, repoRoot, _ in
        events.withValue { $0.append("createForExisting:\(name)") }
        return Worktree(
          id: "\(repoRoot.path)/worktrees/\(name)",
          name: name,
          detail: "",
          workingDirectory: URL(fileURLWithPath: "\(repoRoot.path)/worktrees/\(name)"),
          repositoryRootURL: repoRoot,
        )
      }
      $0.terminalClient.send = { _ in }
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(events.value == [
      "fetchRemote:origin",
      "branchExists:\(branchName)",
      "fetchRefspec:origin:\(branchName)",
      "createForExisting:\(branchName)",
    ])
  }

  @Test(.dependencies) func existingBranchFallsBackToRefspecWhenMissing() async throws {
    let request = Self.makeRequest(
      selection: .existingBranch(name: "feat/remote-only"),
      prompt: "work on a branch",
      fetchOriginBeforeCreation: true
    )
    let events = LockIsolated<[String]>([])
    try await withDependencies {
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { remote, _ in
        events.withValue { $0.append("fetchRemote:\(remote)") }
      }
      $0.gitClient.branchExists = { _, _ in false }
      $0.gitClient.fetchBranchRefspec = { name, remote, _ in
        events.withValue { $0.append("fetchRefspec:\(remote):\(name)") }
      }
      $0.gitClient.createWorktreeForExistingBranch = { name, repoRoot, _ in
        events.withValue { $0.append("createForExisting:\(name)") }
        return Worktree(
          id: "\(repoRoot.path)/worktrees/\(name)",
          name: name,
          detail: "",
          workingDirectory: URL(fileURLWithPath: "\(repoRoot.path)/worktrees/\(name)"),
          repositoryRootURL: repoRoot,
        )
      }
      $0.terminalClient.send = { _ in }
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
    #expect(events.value == [
      "fetchRemote:origin",
      "fetchRefspec:origin:feat/remote-only",
      "createForExisting:feat/remote-only",
    ])
  }

  // MARK: - Conflict detection

  @Test(.dependencies) func existingBranchAlreadyCheckedOutThrowsConflict() async throws {
    let branchName = "feat/already-elsewhere"
    let request = Self.makeRequest(
      selection: .existingBranch(name: branchName),
      prompt: "Continue work"
    )
    // Path that does NOT match where SessionSpawner would compute its
    // target — the conflict guard fires when these differ.
    let conflictingURL = URL(fileURLWithPath: "/tmp/conflict/elsewhere/\(branchName)")
      .standardizedFileURL
    let conflictingWorktree = Worktree(
      id: conflictingURL.path(percentEncoded: false),
      name: branchName,
      detail: "",
      workingDirectory: conflictingURL,
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"),
      branch: branchName
    )
    let createCalled = LockIsolated<Bool>(false)
    do {
      try await withDependencies {
        $0.gitClient.branchExists = { _, _ in true }
        $0.gitClient.worktrees = { _ in [conflictingWorktree] }
        $0.gitClient.createWorktreeForExistingBranch = { _, _, _ in
          createCalled.setValue(true)
          return conflictingWorktree
        }
        $0.terminalClient.send = { _ in }
      } operation: {
        _ = try await SessionSpawner.spawnLocal(request)
      }
      Issue.record("Expected branchAlreadyCheckedOut conflict to throw")
    } catch let error as NewTerminalError {
      guard case .branchAlreadyCheckedOut(let branch, let existing) = error else {
        Issue.record("Wrong NewTerminalError case: \(error)")
        return
      }
      #expect(branch == branchName)
      #expect(existing.workingDirectory == conflictingURL)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    #expect(createCalled.value == false, "Conflict must short-circuit before git worktree add")
  }

  @Test(.dependencies) func existingBranchAtSamePathDoesNotConflict() async throws {
    // When the existing worktree's path matches the path SessionSpawner
    // would adopt anyway, no conflict — adoption already covers it. We
    // only assert that we don't *throw*; the spawn itself flows through
    // `createWorktreeForExistingBranch` (or adopt, depending on FS).
    let branchName = "feat/same-path"
    let request = Self.makeRequest(
      selection: .existingBranch(name: branchName),
      prompt: "Resume"
    )
    let baseDirectory = SupacoolPaths.worktreeBaseDirectory(
      for: URL(fileURLWithPath: "/tmp/repo"),
      globalDefaultPath: nil,
      repositoryOverridePath: nil
    )
    let samePathURL = baseDirectory
      .appending(path: branchName, directoryHint: .isDirectory)
      .standardizedFileURL
    let sameWorktree = Worktree(
      id: samePathURL.path(percentEncoded: false),
      name: branchName,
      detail: "",
      workingDirectory: samePathURL,
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"),
      branch: branchName
    )
    try await withDependencies {
      $0.gitClient.branchExists = { _, _ in true }
      $0.gitClient.worktrees = { _ in [sameWorktree] }
      $0.gitClient.createWorktreeForExistingBranch = { _, _, _ in sameWorktree }
      $0.terminalClient.send = { _ in }
    } operation: {
      _ = try await SessionSpawner.spawnLocal(request)
    }
  }

  // MARK: - Helpers

  private static func makeRepository(
    id: String = "/tmp/repo",
    name: String = "test-repo",
    worktrees: [Worktree] = []
  ) -> Repository {
    Repository(
      id: id,
      rootURL: URL(fileURLWithPath: id),
      name: name,
      worktrees: IdentifiedArray(uniqueElements: worktrees)
    )
  }

  private static func makeRequest(
    repository: Repository = makeRepository(),
    selection: WorkspaceSelection = .repoRoot,
    agent: AgentType? = .claude,
    prompt: String = "Do the thing",
    planMode: Bool = false,
    remoteControl: Bool = false,
    remoteControlName: String? = nil,
    model: String? = nil,
    bypassPermissions: Bool = true,
    fetchOriginBeforeCreation: Bool = false,
    pullRequestLookup: PullRequestLookupState = .idle
  ) -> SessionSpawner.LocalRequest {
    SessionSpawner.LocalRequest(
      sessionID: UUID(),
      repository: repository,
      selection: selection,
      agent: agent,
      prompt: prompt,
      planMode: planMode,
      remoteControl: remoteControl,
      remoteControlName: remoteControlName,
      model: model,
      bypassPermissions: bypassPermissions,
      fetchOriginBeforeCreation: fetchOriginBeforeCreation,
      rerunOwnedWorktreeID: nil,
      pullRequestLookup: pullRequestLookup,
      suggestedDisplayName: nil,
      removeBackingWorktreeOnDelete: false
    )
  }

  /// A `createWorktreeStream` stand-in: yields `lines` as stderr output, then
  /// the finished worktree under `<repoRoot>/worktrees/<name>`.
  nonisolated private static func worktreeStream(
    name: String,
    repoRoot: URL,
    lines: [String] = []
  ) -> AsyncThrowingStream<GitWorktreeCreateEvent, Error> {
    AsyncThrowingStream { continuation in
      for line in lines {
        continuation.yield(.outputLine(ShellStreamLine(source: .stderr, text: line)))
      }
      continuation.yield(
        .finished(
          Worktree(
            id: "\(repoRoot.path)/worktrees/\(name)",
            name: name,
            detail: "",
            workingDirectory: URL(fileURLWithPath: "\(repoRoot.path)/worktrees/\(name)"),
            repositoryRootURL: repoRoot,
          )
        )
      )
      continuation.finish()
    }
  }
}
