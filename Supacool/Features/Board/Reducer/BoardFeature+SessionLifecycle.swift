import ComposableArchitecture
import Foundation
import IdentifiedCollections

private nonisolated let boardLogger = SupaLogger("Board")

/// The session-lifecycle reducer handlers — create, park, resume/reconnect,
/// convert-to-worktree, rerun, and spawn completion/failure — plus the
/// remote/worktree resume helpers, mechanically extracted from
/// `BoardFeature.swift`; behavior identical.
extension BoardFeature {
  func reduceCreateSession(state: inout State, session: AgentSession) -> Effect<Action> {
    state.$sessions.withLock { $0.append(session) }
    if let bookmarkID = session.sourceBookmarkID {
      state.bookmarkSpawnInFlight.remove(bookmarkID)
    }
    // Surface a short-lived "Starting session" tray card so the user
    // sees the spawn is underway without having to hunt the new card
    // on a crowded board. The card clears on busy=true, when the
    // session is observed live, or via × dismiss. Card id is anchored
    // to `session.id` so lookups are trivial and tests stay
    // deterministic without injecting a `uuid` dependency.
    let creatingCard = TrayCard(
      id: session.id,
      kind: .sessionCreating(sessionID: session.id, displayName: session.displayName)
    )
    state.trayCards.append(creatingCard)
    TranscriptRecorder.shared.append(
      event: .sessionLifecycle(
        kind: "created",
        context: Self.lifecycleCreatedContext(for: session),
        at: Date()
      ),
      tabID: TerminalTabID(rawValue: session.id)
    )
    // Intentionally do NOT focus the new session. Spawning an agent
    // is background work; the user stays on the board and sees the
    // new card appear in "In Progress." They can tap in when ready.
    return autoDisplayNameEffect(for: session)
  }

  func reduceParkSession(state: inout State, id: AgentSession.ID, repositories: [Repository]) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else {
      return .none
    }
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].parked = true
      sessions[index].parkedActive = false
      sessions[index].parkedUntil = nil
      sessions[index].wokeFromSnoozeAt = nil
      // Clear busy on ALL terminals — a parked card must never read
      // .interrupted off a stale secondary flag after the next quit.
      for terminalIndex in sessions[index].terminals.indices {
        sessions[index].terminals[terminalIndex].lastKnownBusy = false
        sessions[index].terminals[terminalIndex].lastBusyTransitionAt = nil
      }
      sessions[index].updatePrimaryTerminal { $0.lastActivityAt = now }
    }
    state.reinitializingSessionIDs.remove(id)
    TranscriptRecorder.shared.append(
      event: .sessionLifecycle(kind: "parked", context: "detached", at: now),
      tabID: TerminalTabID(rawValue: id)
    )
    // Drop focus if we're parking the focused session.
    if state.focusedSessionID == id {
      state.focusedSessionID = nil
    }
    // Destroy the PTY so the session stops consuming resources.
    // We build the worktree value the same way the resume paths do,
    // pinning .id to session.worktreeID so the terminal manager's
    // state lookup hits the right key.
    guard let repository = repositories.first(where: { $0.id == session.repositoryID }) else {
      return .none
    }
    let worktree = Self.resumeWorktree(for: session, repository: repository)
    let shouldReleaseOwnedProcesses = Self.allSessionsParked(
      inWorkspace: session.currentWorkspacePath,
      sessions: state.sessions
    )
    let releasePath = session.currentWorkspacePath
    let lifecycleEffect = prepareAutoStopLifecycleEffect(
      &state,
      session: session,
      reason: .park,
      sessions: state.sessions
    )
    // Every agent-hosting tab dies, not just the primary — a secondary
    // agent left running in an aux tab would keep burning tokens on a
    // "parked" session. Panes die with their host tab.
    let tabIDsToDestroy = Array(Set([id] + session.agentHostTabIDs))
    let terminalEffect: Effect<Action> = .run { _ in
      for tabID in tabIDsToDestroy {
        await terminalClient.send(
          .destroyTab(worktree, tabID: TerminalTabID(rawValue: tabID))
        )
      }
      if shouldReleaseOwnedProcesses {
        await terminalClient.send(.releaseOwnedProcesses(worktreePath: releasePath))
      }
    }
    return .merge(lifecycleEffect, terminalEffect)
  }

  func reduceParkActiveSession(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else {
      return .none
    }
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].parked = true
      sessions[index].parkedActive = true
      sessions[index].parkedUntil = nil
      sessions[index].wokeFromSnoozeAt = nil
      sessions[index].updatePrimaryTerminal { $0.lastActivityAt = now }
    }
    state.reinitializingSessionIDs.remove(id)
    TranscriptRecorder.shared.append(
      event: .sessionLifecycle(kind: "parked", context: "active", at: now),
      tabID: TerminalTabID(rawValue: id)
    )
    if state.focusedSessionID == id {
      state.focusedSessionID = nil
    }
    guard Self.allSessionsParked(
      inWorkspace: session.currentWorkspacePath,
      sessions: state.sessions
    ) else {
      return .none
    }
    let releasePath = session.currentWorkspacePath
    let lifecycleEffect = prepareAutoStopLifecycleEffect(
      &state,
      session: session,
      reason: .park,
      sessions: state.sessions
    )
    let releaseEffect: Effect<Action> = .run { _ in
      await terminalClient.send(.releaseOwnedProcesses(worktreePath: releasePath))
    }
    return .merge(lifecycleEffect, releaseEffect)
  }

  func reduceResumeDetachedSession(
    state: inout State,
    id: AgentSession.ID,
    repositories: [Repository],
    focusOnComplete: Bool
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else {
      return .none
    }
    guard let sessionID = session.agentNativeSessionID, !sessionID.isEmpty else {
      return .send(.resumeFailed(id: id, message: "No captured session id to resume."))
    }
    guard let agent = session.agent else {
      return .send(.resumeFailed(id: id, message: "Shell sessions can't be resumed."))
    }
    guard let repository = repositories.first(where: { $0.id == session.repositoryID }) else {
      return .send(.resumeFailed(id: id, message: "Repository no longer registered."))
    }
    // CRITICAL: the worktree object we pass to the terminal client MUST
    // have `id == session.worktreeID`. `WorktreeTerminalManager` keys its
    // `states` dictionary by `worktree.id`, and `FullScreenTerminalView`
    // probes that dictionary with `session.worktreeID` verbatim. Supacool
    // may discover a worktree record with a slightly different id (e.g.
    // trailing-slash normalization), so if we picked up that record here
    // the tab would land under a different key and the detached view
    // would never resolve it — looking like "resume does nothing".
    let worktree = Self.resumeWorktree(for: session, repository: repository)
    // Reset transient status so the card immediately reflects the new run.
    // ALL terminals: stale `lastKnownBusy` on a secondary would otherwise
    // re-interrupt the card after the next quit.
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].parked = false
      sessions[index].parkedActive = false
      for terminalIndex in sessions[index].terminals.indices {
        sessions[index].terminals[terminalIndex].lastKnownBusy = false
        sessions[index].terminals[terminalIndex].lastBusyTransitionAt = nil
      }
      sessions[index].updatePrimaryTerminal { $0.lastActivityAt = Date() }
    }
    state.reinitializingSessionIDs.insert(id)
    TranscriptRecorder.shared.append(
      event: .sessionLifecycle(kind: "resumed", context: "captured-id", at: Date()),
      tabID: TerminalTabID(rawValue: id)
    )
    let bypassPermissions = Self.readBypassPermissions()
    guard
      let resumeCommand = agent.resumeCommand(
        sessionID: sessionID,
        bypassPermissions: bypassPermissions,
        model: session.model
      )
    else {
      return .send(
        .resumeFailed(id: id, message: "\(agent.displayName) doesn't support resume by id.")
      )
    }
    if focusOnComplete {
      state.focusedSessionID = id
    }
    let command = resumeCommand + "\r"
    return .run {
      [
        terminalClient, piSettingsClient, antigravityHooks, gitClient, nativeSessionLocator, agent, worktree,
        repository, clock, session,
      ] send in
      // Guardrail: never launch the resume command into a directory that no
      // longer exists. If this is an owns-worktree session whose checkout was
      // deleted (trash → restore), put the worktree back at its exact original
      // path first — otherwise the shell falls back to an unrelated cwd and
      // `claude --resume` reports "No conversation found" even though the
      // transcript is intact. See `recreateWorktreeIfMissing`.
      if let failure = await Self.recreateWorktreeIfMissing(
        at: worktree.workingDirectory,
        repository: repository,
        gitClient: gitClient
      ) {
        await send(.resumeFailed(id: id, message: failure))
        return
      }
      if agent.id == "pi" {
        do {
          try await piSettingsClient.install()
        } catch {
          boardLogger.warning("Failed to auto-install Pi extension: \(error)")
        }
      }
      if agent.id == AntigravityHooksInstaller.agentName {
        do {
          try await antigravityHooks.install(worktree.workingDirectory)
        } catch {
          boardLogger.warning("Failed to auto-install agy hooks: \(error)")
        }
      }
      await terminalClient.send(
        .createTabWithInput(
          worktree,
          input: command,
          runSetupScriptIfNew: false,
          id: id
        )
      )
      let recoveredIDs = await Self.recoverSecondaryNativeSessionIDs(
        for: session,
        workingDirectory: worktree.workingDirectory.path,
        locator: nativeSessionLocator,
        send: send
      )
      await Self.resumeSecondaryAgents(
        jobs: Self.secondaryResumeJobs(
          for: session,
          recoveredNativeSessionIDs: recoveredIDs,
          bypassPermissions: bypassPermissions
        ),
        sessionID: id,
        worktree: worktree,
        terminalClient: terminalClient,
        clock: clock,
        send: send
      )
    }
  }

  /// One secondary agent terminal to bring back during Resume.
  struct SecondaryResumeJob: Sendable, Equatable {
    let terminalID: UUID
    let hostTabID: UUID?
    let command: String
  }

  /// Secondary agents — aux-tab agents and hook-adopted split panes —
  /// resume alongside the primary, each with its own captured id (or one
  /// recovered from the agent's session store). No model flag: they were
  /// hand-typed, and resume continues on the conversation's model anyway.
  /// Without any id the agent's resume picker opens instead, so the tab
  /// still comes back as the agent rather than as a blank shell. Only
  /// terminals whose agent supports neither are skipped; their records
  /// survive for a later manual re-launch.
  static func secondaryResumeJobs(
    for session: AgentSession,
    recoveredNativeSessionIDs: [UUID: String] = [:],
    bypassPermissions: Bool
  ) -> [SecondaryResumeJob] {
    session.agentTerminals
      .filter { $0.id != session.primaryTerminalID }
      .compactMap { terminal in
        guard
          let command = secondaryResumeCommand(
            for: terminal,
            nativeSessionID: terminal.agentNativeSessionID ?? recoveredNativeSessionIDs[terminal.id],
            bypassPermissions: bypassPermissions
          )
        else {
          boardLogger.warning(
            "Resume: skipping secondary terminal \(terminal.id) — agent supports no resume"
          )
          return nil
        }
        return SecondaryResumeJob(
          terminalID: terminal.id,
          hostTabID: terminal.hostTabID,
          command: command
        )
      }
  }

  /// How Resume relaunches one secondary agent terminal: by id when one is
  /// known, else through the agent's resume picker. `nil` means Resume
  /// can't bring it back, so launch-time reattach may restore it as a shell.
  static func secondaryResumeCommand(
    for terminal: SessionTerminal,
    nativeSessionID: String?,
    bypassPermissions: Bool
  ) -> String? {
    guard terminal.role == .agent, let agent = terminal.agent else { return nil }
    if let nativeSessionID, !nativeSessionID.isEmpty,
      let command = agent.resumeCommand(
        sessionID: nativeSessionID,
        bypassPermissions: bypassPermissions,
        model: nil
      )
    {
      return command
    }
    return agent.resumePickerCommand(bypassPermissions: bypassPermissions)
  }

  /// Secondary agent terminals whose hooks never reported an id (Codex in
  /// shared-daemon mode misrouted them to another tab) get one more chance:
  /// look the conversation up in the agent's own session store. Recovered
  /// ids are persisted so the next Resume goes straight to `resume <id>`.
  private static func recoverSecondaryNativeSessionIDs(
    for session: AgentSession,
    workingDirectory: String,
    locator: NativeSessionLocatorClient,
    send: Send<Action>
  ) async -> [UUID: String] {
    var recovered: [UUID: String] = [:]
    for terminal in session.agentTerminals
    where terminal.id != session.primaryTerminalID && (terminal.agentNativeSessionID ?? "").isEmpty {
      guard let agent = terminal.agent,
        let nativeID = await locator.locate(
          NativeSessionLocatorClient.Query(
            agentID: agent.id,
            workingDirectory: workingDirectory,
            initialPrompt: terminal.initialPrompt,
            createdAt: terminal.createdAt
          )
        ),
        !nativeID.isEmpty
      else { continue }
      recovered[terminal.id] = nativeID
      await send(
        ._secondaryNativeSessionRecovered(id: session.id, terminalID: terminal.id, nativeSessionID: nativeID)
      )
    }
    return recovered
  }

  /// The effect-side half of multi-agent Resume: bring each secondary
  /// back — tab terminals as their own tabs, pane terminals split into
  /// their host tab (or flattened into a tab when the host didn't come
  /// back) — then land the user on the primary tab.
  private static func resumeSecondaryAgents(
    jobs: [SecondaryResumeJob],
    sessionID: AgentSession.ID,
    worktree: Worktree,
    terminalClient: TerminalClient,
    clock: any Clock<Duration>,
    send: Send<Action>
  ) async {
    guard !jobs.isEmpty else { return }
    // Let the primary tab's tree exist before splitting into it, then
    // stagger spawns like the eager-reattach path (concurrent setuid
    // `login` forks race in dyld — see the reattach effect).
    try? await clock.sleep(for: .milliseconds(400))
    // Tabs before panes so a pane whose host is an aux agent tab finds
    // its tree.
    for job in jobs where job.hostTabID == nil {
      await terminalClient.send(
        .createTabWithInput(
          worktree,
          input: job.command + "\r",
          runSetupScriptIfNew: false,
          id: job.terminalID
        )
      )
      try? await clock.sleep(for: .milliseconds(150))
    }
    for job in jobs {
      guard let hostTabID = job.hostTabID else { continue }
      if terminalClient.tabExists(worktree.id, TerminalTabID(rawValue: hostTabID)) {
        await terminalClient.send(
          .splitTabWithInput(
            worktree,
            tabID: TerminalTabID(rawValue: hostTabID),
            direction: .horizontal,
            input: job.command,
            id: job.terminalID
          )
        )
      } else {
        // The host tab didn't come back (snapshot drift) — degrade by
        // flattening: the pane becomes its own tab rather than losing
        // the agent. The record is fixed up so future hooks and resumes
        // treat it as a tab terminal.
        boardLogger.warning(
          "Resume: host tab \(hostTabID) missing for pane \(job.terminalID); promoting to tab"
        )
        await terminalClient.send(
          .createTabWithInput(
            worktree,
            input: job.command + "\r",
            runSetupScriptIfNew: false,
            id: job.terminalID
          )
        )
        await send(._paneTerminalPromotedToTab(id: sessionID, terminalID: job.terminalID))
      }
      try? await clock.sleep(for: .milliseconds(150))
    }
    // Land the user on the primary tab, not whichever spawned last.
    await terminalClient.send(.selectTab(worktree, tabID: TerminalTabID(rawValue: sessionID)))
  }

  func reduceResumeDetachedSessionWithPicker(
    state: inout State,
    id: AgentSession.ID,
    repositories: [Repository]
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else {
      return .none
    }
    guard let agent = session.agent else {
      return .send(.resumeFailed(id: id, message: "Shell sessions can't be resumed."))
    }
    guard let repository = repositories.first(where: { $0.id == session.repositoryID }) else {
      return .send(.resumeFailed(id: id, message: "Repository no longer registered."))
    }
    let worktree = Self.resumeWorktree(for: session, repository: repository)
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].parked = false
      sessions[index].parkedActive = false
      for terminalIndex in sessions[index].terminals.indices {
        sessions[index].terminals[terminalIndex].lastKnownBusy = false
        sessions[index].terminals[terminalIndex].lastBusyTransitionAt = nil
      }
      sessions[index].updatePrimaryTerminal { $0.lastActivityAt = Date() }
    }
    state.reinitializingSessionIDs.insert(id)
    TranscriptRecorder.shared.append(
      event: .sessionLifecycle(kind: "resumed", context: "picker", at: Date()),
      tabID: TerminalTabID(rawValue: id)
    )
    guard
      let pickerCommand =
        agent.resumePickerCommand(bypassPermissions: Self.readBypassPermissions())
    else {
      return .send(
        .resumeFailed(id: id, message: "\(agent.displayName) has no resume picker.")
      )
    }
    state.focusedSessionID = id
    let command = pickerCommand + "\r"
    return .run {
      [terminalClient, piSettingsClient, antigravityHooks, gitClient, agent, worktree, repository] send in
      // Same cwd sensitivity as the captured-id path: the resume picker only
      // lists conversations belonging to the current directory's project, so a
      // missing worktree would show an empty (or wrong) picker.
      if let failure = await Self.recreateWorktreeIfMissing(
        at: worktree.workingDirectory,
        repository: repository,
        gitClient: gitClient
      ) {
        await send(.resumeFailed(id: id, message: failure))
        return
      }
      if agent.id == "pi" {
        do {
          try await piSettingsClient.install()
        } catch {
          boardLogger.warning("Failed to auto-install Pi extension: \(error)")
        }
      }
      if agent.id == AntigravityHooksInstaller.agentName {
        do {
          try await antigravityHooks.install(worktree.workingDirectory)
        } catch {
          boardLogger.warning("Failed to auto-install agy hooks: \(error)")
        }
      }
      await terminalClient.send(
        .createTabWithInput(
          worktree,
          input: command,
          runSetupScriptIfNew: false,
          id: id
        )
      )
    }
  }

  func reduceRestoreShellSessionLayout(
    state: inout State,
    id: AgentSession.ID,
    repositories: [Repository]
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else {
      return .none
    }
    guard session.agent == nil, !session.isRemote else {
      return .send(
        .resumeFailed(id: id, message: "Only local shell sessions can restore a shell layout.")
      )
    }
    guard let repository = repositories.first(where: { $0.id == session.repositoryID }) else {
      return .send(.resumeFailed(id: id, message: "Repository no longer registered."))
    }
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].parked = false
      sessions[index].parkedActive = false
      sessions[index].updatePrimaryTerminal {
        $0.lastKnownBusy = false
        $0.lastBusyTransitionAt = nil
        $0.lastActivityAt = now
      }
    }
    state.reinitializingSessionIDs.insert(id)
    state.focusedSessionID = id
    TranscriptRecorder.shared.append(
      event: .sessionLifecycle(kind: "restored-shell-layout", context: nil, at: now),
      tabID: TerminalTabID(rawValue: id)
    )
    let worktree = Self.shellRestoreWorktree(for: session, repository: repository)
    return .run { _ in
      await terminalClient.send(
        .restoreShellLayout(worktree, tabID: TerminalTabID(rawValue: id))
      )
    }
  }

  func reduceReconnectRemoteSession(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    guard
      let session = state.sessions.first(where: { $0.id == id }),
      let workspaceID = session.remoteWorkspaceID,
      let workspace = state.remoteWorkspaces.first(where: { $0.id == workspaceID }),
      let host = state.remoteHosts.first(where: { $0.id == workspace.hostID }),
      let tmuxSessionName = session.tmuxSessionName
    else {
      return .send(._reconnectFailed(id: id, message: "Remote session metadata is missing."))
    }
    guard let localSocketPath = terminalClient.hookSocketPath() else {
      return .send(._reconnectFailed(id: id, message: "Agent hook socket isn't running."))
    }
    // Reset the disconnected flag and stamp activity so the card
    // flips out of `.disconnected` as soon as the surface comes up.
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].remoteConnectionLost = false
      sessions[index].updatePrimaryTerminal {
        $0.lastKnownBusy = false
        $0.lastBusyTransitionAt = nil
        $0.lastActivityAt = Date()
      }
    }
    state.reinitializingSessionIDs.insert(id)
    let invocation = RemoteSpawnInvocation(
      sshAlias: host.sshAlias,
      user: host.connection.user,
      hostname: host.connection.hostname,
      port: host.connection.port,
      identityFile: host.connection.identityFile,
      deferToSSHConfig: host.deferToSSHConfig,
      remoteWorkingDirectory: workspace.remoteWorkingDirectory,
      remoteSocketPath: Self.remoteSocketPath(for: id, host: host),
      localSocketPath: localSocketPath,
      tmuxSessionName: tmuxSessionName,
      worktreeID: session.worktreeID,
      tabID: id,
      surfaceID: id,
      agentCommand: session.agent.map { Self.remoteAgentCommand(for: $0, session: session) },
      agent: session.agent
    )
    let sshCommand = remoteSpawnClient.sshInvocation(invocation)
    let worktree = Self.remoteShimWorktree(for: session)
    // Ensure the old (dead) tab entry is gone before the new spawn,
    // so `createRemoteTab` re-registers under the same UUID without
    // colliding with the stale one.
    return .run { _ in
      await terminalClient.send(.destroyTab(worktree, tabID: TerminalTabID(rawValue: id)))
      await terminalClient.send(
        .createRemoteTab(worktree, command: sshCommand, id: id, surfaceID: id)
      )
    }
  }

  func reduceConvertSessionToWorktree(
    state: inout State,
    id: AgentSession.ID,
    branchName: String,
    repositories: [Repository]
  ) -> Effect<Action> {
    let trimmedBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedBranch.isEmpty,
      let session = state.sessions.first(where: { $0.id == id }),
      let repository = repositories.first(where: { $0.id == session.repositoryID })
    else {
      return .none
    }
    let repoRoot = repository.rootURL
    let worktreeID = session.worktreeID
    let tabID = TerminalTabID(rawValue: session.id)
    return .run { [gitClient, terminalClient] send in
      do {
        let baseDirectory = SupacoolPaths.worktreeBaseDirectory(
          for: repoRoot,
          globalDefaultPath: nil,
          repositoryOverridePath: nil
        )
        let worktree = try await gitClient.createWorktree(
          trimmedBranch,
          repoRoot,
          baseDirectory,
          false,
          false,
          ""
        )
        await send(
          ._convertSessionToWorktreeSucceeded(
            id: id,
            newWorkspacePath: worktree.id
          )
        )
        let escapedPath = worktree.id.replacingOccurrences(of: "'", with: "'\\''")
        await terminalClient.send(
          .sendText(
            worktreeID: worktreeID,
            tabID: tabID,
            text: "cd '\(escapedPath)'"
          )
        )
      } catch {
        await send(
          ._convertSessionToWorktreeFailed(
            id: id,
            message: error.localizedDescription
          )
        )
      }
    }
  }

  func reduceRerunDetachedSession(
    state: inout State,
    id: AgentSession.ID,
    repositories: [Repository]
  ) -> Effect<Action> {
    guard let previous = state.sessions.first(where: { $0.id == id }) else {
      return .none
    }
    // Pop focus so the user lands on the sheet with the board
    // behind it. Crucially, do NOT remove the previous session
    // here — wait until the new session is created. A failed
    // create or a cancelled sheet would otherwise lose the
    // original card and its prompt.
    state.pendingRerunSessionID = previous.id
    state.focusedSessionID = nil
    state.newTerminalSheet = NewTerminalFeature.State(
      availableRepositories: IdentifiedArray(uniqueElements: repositories),
      rerunFrom: previous
    )
    return .none
  }

  func reduceSessionSpawnCompleted(state: inout State, session: AgentSession) -> Effect<Action> {
    if let discard = discardCancelledSpawn(&state, session: session) {
      // The rerun's original card stays put — cancelling means "as if
      // nothing happened", same as dismissing the sheet.
      state.pendingRerunSessionID = nil
      return discard
    }
    var sessionToCreate = session
    // Preserve lineage across rerun so coupled cards/bookmarks stay
    // linked for the replacement incarnation too.
    if let pendingID = state.pendingRerunSessionID,
      let previous = state.sessions.first(where: { $0.id == pendingID })
    {
      if sessionToCreate.sourceBookmarkID == nil {
        sessionToCreate.sourceBookmarkID = previous.sourceBookmarkID
      }
      if sessionToCreate.debugSourceSessionID == nil {
        sessionToCreate.debugSourceSessionID = previous.debugSourceSessionID
      }
    }
    // Refresh the placeholder's displayName in case it was refined
    // (e.g. PR-context displayName is set on the AgentSession).
    if let index = state.trayCards.firstIndex(where: { $0.id == sessionToCreate.id }) {
      state.trayCards[index].kind = .sessionCreating(
        sessionID: sessionToCreate.id,
        displayName: sessionToCreate.displayName
      )
    }
    if let pendingID = state.pendingRerunSessionID {
      state.$sessions.withLock { $0.removeAll(where: { $0.id == pendingID }) }
      state.pendingRerunSessionID = nil
    }
    return .send(.createSession(sessionToCreate))
  }

  func reduceSessionSpawnFailed(
    state: inout State,
    sessionID: AgentSession.ID,
    message: String,
    draftSnapshot: Draft?
  ) -> Effect<Action> {
    boardLogger.warning("Local session \(sessionID) spawn failed: \(message)")
    // Cancelled before it failed — the user already walked away from
    // this one; a red card would only resurrect it.
    if state.cancelledSpawnSessionIDs.remove(sessionID) != nil {
      state.trayCards.removeAll(where: { $0.id == sessionID })
      LinearInboxFeature.clearStartedStamp(forSessionID: sessionID)
      return .none
    }
    // Convert the in-flight placeholder card into a red failure
    // card so the user sees what went wrong instead of watching
    // the "Starting session" toast disappear silently. Falls back
    // to appending a fresh card if the placeholder was already
    // dropped (e.g. user dismissed it manually mid-spawn).
    //
    // `draftSnapshot` (when non-nil) lets the user tap the failed
    // card to reopen the New Terminal sheet with their original
    // values — see `trayCardPrimaryTapped`.
    let displayName: String
    if let index = state.trayCards.firstIndex(where: { $0.id == sessionID }),
      case .sessionCreating(_, let placeholderName) = state.trayCards[index].kind
    {
      displayName = placeholderName
      state.trayCards[index].kind = .sessionSpawnFailed(
        displayName: displayName,
        message: message,
        draftSnapshot: draftSnapshot
      )
    } else {
      displayName = "Session"
      state.trayCards.append(
        TrayCard(
          id: sessionID,
          kind: .sessionSpawnFailed(
            displayName: displayName,
            message: message,
            draftSnapshot: draftSnapshot
          )
        )
      )
    }
    // Keep `pendingRerunSessionID` set so the user's original
    // session card stays put — they can retry.
    //
    // If a Linear inbox ticket was stamped as started by this spawn, revert
    // it to "Start session" — the stamped session will never reach the board.
    LinearInboxFeature.clearStartedStamp(forSessionID: sessionID)
    return .none
  }

  // MARK: - Remote helpers

  /// Remote-side socket path the reverse-forward binds to. Per-session so
  /// concurrent remote tabs don't fight over a single path. Lives under
  /// `/tmp` so cleanup on remote reboot is automatic.
  fileprivate static func remoteSocketPath(for id: AgentSession.ID, host: RemoteHost) -> String {
    let short = id.uuidString.lowercased().prefix(12)
    let dir = host.overrides.effectiveRemoteTmpdir
    return "\(dir)/supacool-hook-\(short).sock"
  }

  /// Synthesizes the `Worktree` value the terminal manager keys by for
  /// remote sessions. `id` must match `session.worktreeID` so the
  /// existing classifier lookups land on the right key.
  fileprivate static func remoteShimWorktree(for session: AgentSession) -> Worktree {
    Worktree(
      id: session.worktreeID,
      name: session.displayName,
      detail: "",
      workingDirectory: URL(fileURLWithPath: "/"),
      repositoryRootURL: URL(fileURLWithPath: "/")
    )
  }

  /// The command string tmux exec's on the remote for a given agent.
  /// Uses the agent's existing run/resume helpers so local and remote
  /// stay in lockstep; falls back to a fresh run for agents without a
  /// captured session id.
  fileprivate static func remoteAgentCommand(
    for agent: AgentType,
    session: AgentSession
  ) -> String {
    let bypass = readBypassPermissions()
    if let resumeID = session.agentNativeSessionID, !resumeID.isEmpty,
      let resumeCommand = agent.resumeCommand(
        sessionID: resumeID,
        bypassPermissions: bypass,
        model: session.model
      )
    {
      return resumeCommand
    }
    return agent.command(
      prompt: session.initialPrompt,
      bypassPermissions: bypass,
      model: session.model
    )
  }

  fileprivate static func shellRestoreWorktree(
    for session: AgentSession,
    repository: Repository
  ) -> Worktree {
    let workingDirectory = URL(fileURLWithPath: session.currentWorkspacePath).standardizedFileURL
    return Worktree(
      id: session.worktreeID,
      name: workingDirectory.lastPathComponent,
      detail: "",
      workingDirectory: workingDirectory,
      repositoryRootURL: repository.rootURL.standardizedFileURL
    )
  }

  /// True when every session whose `currentWorkspacePath` matches the
  /// given path is parked. Empty match (no sessions found) returns
  /// false so we don't fire `releaseOwnedProcesses` for a worktree we
  /// don't actually own.
  fileprivate static func allSessionsParked(
    inWorkspace path: String,
    sessions: [AgentSession]
  ) -> Bool {
    let matching = sessions.filter { $0.currentWorkspacePath == path }
    guard !matching.isEmpty else { return false }
    return matching.allSatisfy(\.parked)
  }

  /// One auxiliary terminal that needs its tab re-spawned at launch.
  struct AuxiliaryReattachJob: Sendable, Equatable {
    let worktree: Worktree
    let tabID: UUID
  }

  /// Walk all sessions and emit a reattach job for every auxiliary
  /// terminal whose owning repository is registered. The agent (primary)
  /// terminal is skipped so an `.interrupted` card stays distinguishable
  /// — the user reanimates via Resume/Rerun explicitly. Remote sessions
  /// are skipped: their tabs are tied to live ssh and tmux state that
  /// the reattach path doesn't understand. Repositories that aren't
  /// registered any more (e.g. user removed a repo between quits) are
  /// silently skipped — the corresponding session is already
  /// `.disconnected` / `.detached` in the UI.
  static func collectAuxiliaryReattachJobs(
    sessions: [AgentSession],
    repositories: [Repository]
  ) -> [AuxiliaryReattachJob] {
    var jobs: [AuxiliaryReattachJob] = []
    for session in sessions where !session.isRemote {
      guard !session.auxiliaryTerminals.isEmpty else { continue }
      guard let repository = repositories.first(where: { $0.id == session.repositoryID })
      else { continue }
      let worktree = Self.resumeWorktree(for: session, repository: repository)
      for terminal in session.auxiliaryTerminals {
        // Pane terminals live inside another tab's split tree — their id
        // is a SURFACE UUID and must never be spawned as a tab.
        if terminal.hostTabID != nil { continue }
        // Agent auxiliaries that Resume can bring back (by id, or through
        // the resume picker when no id was captured) belong to Resume: an
        // eager blank shell here would spend the tab id and make the
        // interrupted agent look like an empty terminal.
        if Self.secondaryResumeCommand(
          for: terminal,
          nativeSessionID: terminal.agentNativeSessionID,
          bypassPermissions: false
        ) != nil {
          continue
        }
        jobs.append(AuxiliaryReattachJob(worktree: worktree, tabID: terminal.id))
      }
    }
    return jobs
  }

  static func resumeWorktree(
    for session: AgentSession,
    repository: Repository
  ) -> Worktree {
    let workingDirectory: URL = {
      if let existing = repository.worktrees.first(where: { $0.id == session.worktreeID }) {
        return existing.workingDirectory
      }
      return URL(fileURLWithPath: session.worktreeID).standardizedFileURL
    }()
    return Worktree(
      id: session.worktreeID,
      name: workingDirectory.lastPathComponent,
      detail: "",
      workingDirectory: workingDirectory,
      repositoryRootURL: repository.rootURL.standardizedFileURL
    )
  }

  /// Re-adds the session's backing worktree checkout from its (surviving)
  /// branch when the directory is gone — the trash-then-restore case.
  ///
  /// Trashing an `owns-worktree` session deletes the checkout immediately
  /// (`git worktree remove`, which keeps the branch ref). Restore only
  /// re-adds the card, so a later Resume would launch `claude --resume <id>`
  /// in a directory that no longer exists; the shell falls back to an
  /// unrelated cwd, and because `claude --resume` scopes its lookup to the
  /// current directory's project hash, the intact conversation becomes
  /// unfindable — the opaque "No conversation found". Re-adding the worktree
  /// at its *exact original path* (`baseDirectory/branchName`, which is how
  /// `worktreeID` was formed) restores the hash so resume resolves.
  ///
  /// No-op for repo-root sessions (`worktreeURL == repo root` — mirroring
  /// `cleanupPlan`, which only ever removes a worktree when
  /// `worktreeID != repositoryID`) and when the directory already exists.
  ///
  /// Recovery ladder, from most faithful to last-resort:
  /// 1. **Local branch** — re-add the exact branch at the exact path. The
  ///    trash-then-restore case; content comes back verbatim.
  /// 2. **Remote branch** — the local ref was pruned but the branch still
  ///    lives on a remote (e.g. an open PR branch). A targeted refspec fetch
  ///    pulls it down, then step 1 retries so the *original* content returns.
  /// 3. **Fresh branch** — the branch is gone everywhere (deleted locally,
  ///    never pushed under that name, or merged-and-deleted). The original
  ///    content is unrecoverable, but the agent transcript is keyed by the
  ///    worktree *path*, not the branch — so re-creating a checkout at the
  ///    exact original path still lets `--resume` find the conversation. We
  ///    spin up a fresh branch of the same name off the repo's default base
  ///    rather than dead-ending the user with "Use Rerun to start fresh"
  ///    (which would throw the conversation away too).
  ///
  /// Returns `nil` when the directory is present (or was rebuilt by any step),
  /// or a user-facing message only when every step fails.
  static func recreateWorktreeIfMissing(
    at worktreeURL: URL,
    repository: Repository,
    gitClient: GitClientDependency
  ) async -> String? {
    let standardized = worktreeURL.standardizedFileURL
    guard
      standardized != repository.rootURL.standardizedFileURL,
      !FileManager.default.fileExists(atPath: standardized.path(percentEncoded: false))
    else { return nil }
    // A slow step-2 fetch invites a second Resume (or Restore + Resume); two
    // racing runs make the loser's `wt sw` see the winner's half-made branch.
    return await WorktreeRecreationGate.shared.run(path: standardized.path(percentEncoded: false)) {
      await performWorktreeRecreation(at: standardized, repository: repository, gitClient: gitClient)
    }
  }

  private static func performWorktreeRecreation(
    at standardized: URL,
    repository: Repository,
    gitClient: GitClientDependency
  ) async -> String? {
    // Supacool lays worktrees out as `<baseDirectory>/<branch>`, so the branch
    // is the path's last component and re-adding it reconstructs the identical
    // path the captured session id was recorded under.
    let branchName = standardized.lastPathComponent
    let baseDirectory = standardized.deletingLastPathComponent()

    // 1. Branch still resolves locally.
    if (try? await gitClient.createWorktreeForExistingBranch(
      branchName,
      repository.rootURL,
      baseDirectory
    )) != nil {
      return nil
    }

    // 2. Branch may live on a remote but not be fetched yet — pull it down and
    //    retry the exact-branch checkout so the real content, not a fresh tree,
    //    is what comes back.
    if let remote = (try? await gitClient.remoteNames(repository.rootURL))?.first {
      try? await gitClient.fetchBranchRefspec(branchName, remote, repository.rootURL)
      if (try? await gitClient.createWorktreeForExistingBranch(
        branchName,
        repository.rootURL,
        baseDirectory
      )) != nil {
        return nil
      }
    }

    // 3. Branch is gone everywhere — recreate a fresh checkout at the exact
    //    path so the conversation still resumes.
    let baseRef = await gitClient.automaticWorktreeBaseRef(repository.rootURL) ?? ""
    do {
      _ = try await gitClient.createWorktree(
        branchName,
        repository.rootURL,
        baseDirectory,
        false,
        false,
        baseRef
      )
      boardLogger.warning(
        """
        Resume: original branch "\(branchName)" was gone, recreated a fresh checkout \
        at \(standardized.path(percentEncoded: false)) so the conversation could resume \
        (working tree starts from \(baseRef.isEmpty ? "the default base" : baseRef)).
        """
      )
      return nil
    } catch {
      return "The worktree for this session was deleted and couldn't be recreated "
        + "(branch \"\(branchName)\" may be gone): \(error.localizedDescription). "
        + "Use Rerun to start fresh."
    }
  }
}

/// Joins concurrent worktree recoveries for the same path onto one run, so
/// every caller gets the first run's result instead of racing its git calls.
actor WorktreeRecreationGate {
  static let shared = WorktreeRecreationGate()
  private var inFlight: [String: Task<String?, Never>] = [:]

  func run(path: String, _ work: @escaping @Sendable () async -> String?) async -> String? {
    if let running = inFlight[path] { return await running.value }
    let task = Task { await work() }
    inFlight[path] = task
    let result = await task.value
    inFlight[path] = nil
    return result
  }
}
