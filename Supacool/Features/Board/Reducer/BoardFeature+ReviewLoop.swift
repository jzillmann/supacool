import ComposableArchitecture
import CryptoKit
import Foundation

private nonisolated let reviewLoopLogger = SupaLogger("Board.ReviewLoop")

extension BoardFeature {
  /// Starts a review loop on a session, or replaces a finished / parked one
  /// with a fresh loop. The subject is every PR the session holds open right
  /// now, so a session that merged its first PR and opened a follow-up gets
  /// the follow-up reviewed, and a session with stacked PRs gets them read
  /// together. A reviewer terminal that is still running is reused; otherwise
  /// a new Codex reviewer tab is created.
  func reduceStartReviewLoop(
    state: inout State,
    id: AgentSession.ID,
    repositories: [Repository]
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else { return .none }
    // PRs another session owns are that session's to review and fix.
    let watchedKeys = PullRequestOwnershipIndex(sessions: state.sessions).watchedKeys(of: session)
    guard session.canStartReviewLoop(excluding: watchedKeys),
      let repository = repositories.first(where: { $0.id == session.repositoryID })
    else { return .none }
    let pullRequestURLs = Self.actionablePullRequestURLs(in: session, excluding: watchedKeys)
    guard let firstPullRequestURL = pullRequestURLs.first else { return .none }

    let primaryTabID = TerminalTabID(rawValue: session.primaryTerminalID)
    guard terminalClient.tabExists(session.worktreeID, primaryTabID) else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "Resume the implementation terminal before starting its review loop."
      )
    }

    let now = date.now
    let prompt = Self.initialReviewerPrompt(
      pullRequestURLs: pullRequestURLs,
      round: 1,
      maximumRounds: Self.defaultReviewLoopMaximumRounds
    )
    let existingReviewerID = session.reviewLoop?.reviewerTerminalID.flatMap { reviewerID in
      session.terminals.contains(where: { $0.id == reviewerID })
        && terminalClient.tabExists(session.worktreeID, TerminalTabID(rawValue: reviewerID))
        ? reviewerID : nil
    }
    let reviewerTerminalID = existingReviewerID ?? uuid()
    state.snoozedReviewDecisionIDs.remove(id)
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      if existingReviewerID == nil {
        sessions[index].terminals.append(
          SessionTerminal(
            id: reviewerTerminalID,
            role: .agent,
            agent: .codex,
            initialPrompt: prompt,
            displayName: "Reviewer",
            createdAt: now,
            lastActivityAt: now
          )
        )
      }
      sessions[index].reviewLoop = ReviewLoopState(
        reviewerTerminalID: reviewerTerminalID,
        pullRequestURL: firstPullRequestURL,
        additionalPullRequestURLs: Array(pullRequestURLs.dropFirst()),
        maximumRounds: Self.defaultReviewLoopMaximumRounds,
        startedAt: now,
        updatedAt: now
      )
    }

    if existingReviewerID != nil {
      return .run { _ in
        await terminalClient.send(
          .sendPrompt(
            worktreeID: session.worktreeID,
            tabID: TerminalTabID(rawValue: reviewerTerminalID),
            text: prompt
          )
        )
      }
    }
    let worktree = Self.resumeWorktree(for: session, repository: repository)
    let command = AgentType.codex.command(
      prompt: prompt,
      bypassPermissions: Self.readBypassPermissions()
    )
    return .run { _ in
      await terminalClient.send(
        .createTabWithInput(
          worktree,
          input: command + "\r",
          runSetupScriptIfNew: false,
          id: reviewerTerminalID
        )
      )
    }
  }

  func reduceReviewLoopAgentTurnEnded(
    state: inout State,
    worktreeID: Worktree.ID,
    tabID: UUID,
    surfaceID: UUID,
    agent: String,
    message: String
  ) -> Effect<Action> {
    if let session = state.sessions.first(where: { session in
      guard session.worktreeID == worktreeID,
        let reviewerID = session.reviewLoop?.reviewerTerminalID
      else { return false }
      return tabID == reviewerID || surfaceID == reviewerID
    }), let loop = session.reviewLoop {
      guard agent.lowercased().contains("codex") else {
        reviewLoopLogger.warning("Ignoring non-Codex Stop from reviewer terminal \(tabID)")
        return .none
      }
      return reduceReviewerTurnEnded(
        state: &state,
        session: session,
        loop: loop,
        message: message
      )
    }

    guard
      let session = state.sessions.first(where: { session in
        guard session.worktreeID == worktreeID,
          let loop = session.reviewLoop,
          loop.phase == .fixing || (loop.phase == .needsDecision && loop.pausedDuringFix),
          tabID == session.primaryTerminalID
        else { return false }
        return !session.terminals.contains(where: {
          $0.hostTabID == tabID && $0.id == surfaceID
        })
      })
    else { return .none }

    let agentMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
    updateReviewLoop(state: &state, sessionID: session.id) { loop in
      loop.lastAgentMessage = agentMessage.isEmpty ? nil : Self.capped(agentMessage, limit: 6_000)
    }
    let workspaceURL = URL(fileURLWithPath: session.currentWorkspacePath)
    let pullRequestURLs = session.reviewLoop?.pullRequestURLs ?? []
    return .run { [gitClient, supacoolGithubPR] send in
      let headSHA = await Self.reviewHeadSHA(
        gitClient: gitClient,
        githubPR: supacoolGithubPR,
        pullRequestURLs: pullRequestURLs,
        workspaceURL: workspaceURL
      )
      await send(._reviewLoopImplementationHeadResolved(id: session.id, headSHA: headSHA))
    }
  }

  /// The revision a review round should look at.
  ///
  /// A loop with PRs asks GitHub for the PR heads. The reviewer reads the
  /// PRs, so their heads are the only commits it can review — and the
  /// session's worktree need not hold a PR branch at all: an agent can commit
  /// and push a PR from another session's worktree, and that worktree's
  /// `@{upstream}` then names some unrelated branch (often `origin/main`).
  ///
  /// Several PRs are reviewed as one piece of work, so the revision is every
  /// head, in PR order (see `reviewRevision(heads:)`): a push to any of them
  /// is a new revision. When GitHub does not answer for any PR, the result is
  /// nil. Falling back to the worktree, or to the PRs that did answer, would
  /// review less than the loop certifies.
  ///
  /// A loop without PRs uses the worktree: the pushed upstream head when the
  /// branch tracks one, else local HEAD.
  nonisolated static func reviewHeadSHA(
    gitClient: GitClientDependency,
    githubPR: SupacoolGithubPRClient,
    pullRequestURLs: [String],
    workspaceURL: URL
  ) async -> String? {
    let pullRequests = pullRequestURLs.compactMap { ParsedPullRequestURL.firstMatch(in: $0) }
    guard pullRequests.isEmpty else {
      var heads: [String] = []
      for pullRequest in pullRequests {
        do {
          let head = try await githubPR.fetchHead(pullRequest.owner, pullRequest.repo, pullRequest.number)
          guard !head.headRefOid.isEmpty else { return nil }
          heads.append(head.headRefOid)
        } catch {
          reviewLoopLogger.warning(
            "Could not resolve the head of \(pullRequest.dedupeKey): \(error.localizedDescription)"
          )
          return nil
        }
      }
      return reviewRevision(heads: heads)
    }
    if let published = await gitClient.publishedHeadSHA(workspaceURL), !published.isEmpty {
      return published
    }
    return try? await gitClient.commitHistory(workspaceURL, 1).first?.hash
  }

  /// One PR head is its SHA; several are their SHAs in PR order, comma
  /// separated. `expectedReviewSHA` and `lastReviewedSHA` hold this form.
  nonisolated static func reviewRevision(heads: [String]) -> String {
    heads.joined(separator: ", ")
  }

  /// Whether two revisions name the same commits. Reviewers echo the
  /// expected commits with their own decoration (backticks, PR labels, other
  /// separators), so the full SHAs in each are compared as a set. Text with
  /// no SHA in it compares as itself.
  nonisolated static func isSameRevision(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return false }
    return commitSHAs(in: lhs) == commitSHAs(in: rhs)
  }

  private nonisolated static func commitSHAs(in revision: String) -> Set<String> {
    let shas = revision.lowercased()
      .split(whereSeparator: { !$0.isHexDigit })
      .filter { $0.count >= 7 }
      .map(String.init)
    guard shas.isEmpty else { return Set(shas) }
    let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? [] : [trimmed]
  }

  func reduceReviewLoopImplementationHeadResolved(
    state: inout State,
    id: AgentSession.ID,
    headSHA: String?
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      loop.phase == .fixing || (loop.phase == .needsDecision && loop.pausedDuringFix),
      let reviewerTerminalID = loop.reviewerTerminalID
    else { return .none }

    guard let headSHA, !headSHA.isEmpty else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The implementation turn ended, but Supacool could not resolve its current commit "
          + "(the PR heads on GitHub, or the worktree head when the loop has no PR).",
        pausedDuringFix: true
      )
    }
    guard !Self.isSameRevision(headSHA, loop.lastReviewedSHA) else {
      // Agents end turns while tests, hooks, or a push still run, and they end
      // turns to discuss options or questions with the user in chat. Never pop
      // up a decision card for quiet turns: stay in `.fixing` so the user can
      // take as many chat turns as needed and the next pushed commit continues
      // the loop automatically.
      updateReviewLoop(state: &state, sessionID: id) { updated in
        updated.commitlessTurnCount += 1
      }
      return .none
    }
    guard
      terminalClient.tabExists(
        session.worktreeID,
        TerminalTabID(rawValue: reviewerTerminalID)
      )
    else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The reviewer terminal is no longer running."
      )
    }

    let nextRound = loop.round + 1
    let effectiveMaximumRounds = max(loop.maximumRounds, nextRound)
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }),
        let currentPhase = sessions[index].reviewLoop?.phase,
        currentPhase == .fixing
          || (currentPhase == .needsDecision && sessions[index].reviewLoop?.pausedDuringFix == true)
      else { return }
      sessions[index].reviewLoop?.phase = .reviewing
      sessions[index].reviewLoop?.round = nextRound
      sessions[index].reviewLoop?.maximumRounds = effectiveMaximumRounds
      sessions[index].reviewLoop?.expectedReviewSHA = headSHA
      sessions[index].reviewLoop?.pausedDuringFix = false
      sessions[index].reviewLoop?.commitlessTurnCount = 0
      sessions[index].reviewLoop?.escalationReason = nil
      sessions[index].reviewLoop?.convergenceWarning = nextRound >= Self.reviewLoopWarningRound
      sessions[index].reviewLoop?.updatedAt = now
    }
    let prompt = Self.rereviewPrompt(
      pullRequestURLs: loop.pullRequestURLs,
      headSHA: headSHA,
      round: nextRound,
      maximumRounds: effectiveMaximumRounds,
      previousSummary: loop.lastSummary,
      previousFindings: loop.lastFindings,
      implementerNotes: loop.lastAgentMessage
    )
    let postNotes = postCommentToPullRequests(
      loop: loop,
      title: "Implementer's notes for review round \(nextRound) (`\(headSHA)`)",
      body: loop.lastAgentMessage
    )
    return .merge(
      postNotes,
      .run { _ in
        await terminalClient.send(
          .sendPrompt(
            worktreeID: session.worktreeID,
            tabID: TerminalTabID(rawValue: reviewerTerminalID),
            text: prompt
          )
        )
      }
    )
  }

  /// Opens the session full screen with the terminal the decision is about
  /// active — the implementation terminal when a fix round paused, else the
  /// reviewer — and parks any pending decision instead of answering it.
  ///
  /// The loop stays in `.needsDecision`, so the decision card in the stack and the
  /// orange review pill keep offering the same choices. The user can read the diff
  /// and the reviewer output first, then decide from there.
  func reduceOpenReviewLoopReviewer(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }) else { return .none }
    state.focusedSessionID = id
    if session.reviewLoop?.pausedDuringFix == true {
      state.activeTerminalBySession[id] = session.primaryTerminalID
    } else if let reviewerID = session.reviewLoop?.reviewerTerminalID {
      state.activeTerminalBySession[id] = reviewerID
    }
    return .none
  }

  func reduceDiagnoseReviewLoop(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      let reviewerID = loop.reviewerTerminalID
    else { return .none }
    guard terminalClient.tabExists(session.worktreeID, TerminalTabID(rawValue: reviewerID)) else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The reviewer terminal is no longer running."
      )
    }
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].reviewLoop?.phase = .diagnosing
      sessions[index].reviewLoop?.updatedAt = now
    }
    let prompt = Self.diagnosisPrompt(loop: loop)
    return .run { _ in
      await terminalClient.send(
        .sendPrompt(
          worktreeID: session.worktreeID,
          tabID: TerminalTabID(rawValue: reviewerID),
          text: prompt
        )
      )
    }
  }

  /// The user answered a parked decision with "continue".
  ///
  /// When the reviewer left actionable findings behind — `changes` *or*
  /// `blocked` — continuing means handing those findings to the implementation
  /// agent. Only a decision with nothing left to fix (a parse failure, a stale
  /// report, an empty findings list) re-runs the reviewer, and even then the
  /// commit has to have moved first: re-reviewing an unchanged tree spends a
  /// round to reproduce the findings word for word.
  func reduceContinueReviewLoop(
    state: inout State,
    id: AgentSession.ID,
    additionalRounds: Int
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      loop.phase == .needsDecision
    else { return .none }

    // The open round's findings already reached the agent. Sending them again
    // only makes it repeat its last answer, so continue the round instead.
    if loop.pausedDuringFix {
      return reduceResumeReviewLoopRound(state: &state, id: id)
    }

    let now = date.now

    if let report = loop.pendingFixReport {
      state.$sessions.withLock { sessions in
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].reviewLoop?.maximumRounds = Self.extendedMaximumRounds(
          for: loop,
          additionalRounds: additionalRounds
        )
        sessions[index].reviewLoop?.phase = .fixing
        sessions[index].reviewLoop?.escalationReason = nil
        sessions[index].reviewLoop?.pausedDuringFix = false
        sessions[index].reviewLoop?.updatedAt = now
      }
      return sendFixPrompt(state: &state, session: session, loop: loop, report: report)
    }

    guard let reviewerID = loop.reviewerTerminalID,
      terminalClient.tabExists(session.worktreeID, TerminalTabID(rawValue: reviewerID))
    else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The reviewer terminal is no longer running."
      )
    }

    let workspaceURL = URL(fileURLWithPath: session.currentWorkspacePath)
    let pullRequestURLs = session.reviewLoop?.pullRequestURLs ?? []
    return .run { [gitClient, supacoolGithubPR] send in
      let headSHA = await Self.reviewHeadSHA(
        gitClient: gitClient,
        githubPR: supacoolGithubPR,
        pullRequestURLs: pullRequestURLs,
        workspaceURL: workspaceURL
      )
      await send(
        ._reviewLoopRereviewHeadResolved(
          id: id,
          headSHA: headSHA,
          additionalRounds: additionalRounds
        )
      )
    }
  }

  func reduceReviewLoopRereviewHeadResolved(
    state: inout State,
    id: AgentSession.ID,
    headSHA: String?,
    additionalRounds: Int
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      loop.phase == .needsDecision,
      let reviewerID = loop.reviewerTerminalID
    else { return .none }
    guard terminalClient.tabExists(session.worktreeID, TerminalTabID(rawValue: reviewerID)) else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The reviewer terminal is no longer running."
      )
    }

    guard let resolvedHead = headSHA, !resolvedHead.isEmpty else {
      // Without a head the round has nothing to check the reviewer against,
      // and the prompt would point it at the last reviewed commit again.
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "Supacool could not resolve the current commit for another review pass "
          + "(the PR heads on GitHub, or the worktree head when the loop has no PR).",
        pausedDuringFix: loop.pausedDuringFix
      )
    }
    if Self.isSameRevision(resolvedHead, loop.lastReviewedSHA) {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "Nothing was committed since review round \(loop.round) — \(resolvedHead) is still "
          + "the head, so another review pass would only repeat itself. Open the reviewer, let the "
          + "agent commit a fix, diagnose the architecture, or stop."
      )
    }

    let now = date.now
    let extendedMaximum = Self.extendedMaximumRounds(for: loop, additionalRounds: additionalRounds)
    let nextRound = loop.round + 1
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
      sessions[index].reviewLoop?.maximumRounds = extendedMaximum
      sessions[index].reviewLoop?.pausedDuringFix = false
      sessions[index].reviewLoop?.round = nextRound
      sessions[index].reviewLoop?.phase = .reviewing
      sessions[index].reviewLoop?.commitlessTurnCount = 0
      sessions[index].reviewLoop?.expectedReviewSHA = resolvedHead
      sessions[index].reviewLoop?.escalationReason = nil
      sessions[index].reviewLoop?.updatedAt = now
    }
    let prompt = Self.rereviewPrompt(
      pullRequestURLs: loop.pullRequestURLs,
      headSHA: resolvedHead,
      round: nextRound,
      maximumRounds: extendedMaximum,
      previousSummary: loop.lastSummary,
      previousFindings: loop.lastFindings,
      implementerNotes: loop.lastAgentMessage
    )
    let postNotes = postCommentToPullRequests(
      loop: loop,
      title: "Implementer's notes for review round \(nextRound) (`\(resolvedHead)`)",
      body: loop.lastAgentMessage
    )
    return .merge(
      postNotes,
      .run { _ in
        await terminalClient.send(
          .sendPrompt(
            worktreeID: session.worktreeID,
            tabID: TerminalTabID(rawValue: reviewerID),
            text: prompt
          )
        )
      }
    )
  }

  /// "Continue round": the loop parked because the implementation agent's
  /// turn ended without a commit, but the round is still open. Resolve the
  /// head first — the agent may have committed while the decision waited.
  func reduceResumeReviewLoopRound(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      loop.phase == .needsDecision,
      loop.pausedDuringFix
    else { return .none }
    let workspaceURL = URL(fileURLWithPath: session.currentWorkspacePath)
    let pullRequestURLs = session.reviewLoop?.pullRequestURLs ?? []
    return .run { [gitClient, supacoolGithubPR] send in
      let headSHA = await Self.reviewHeadSHA(
        gitClient: gitClient,
        githubPR: supacoolGithubPR,
        pullRequestURLs: pullRequestURLs,
        workspaceURL: workspaceURL
      )
      await send(._reviewLoopResumeHeadResolved(id: id, headSHA: headSHA))
    }
  }

  /// Reopens the fix round without spending a new one. A head that moved
  /// since the last review goes straight to the reviewer, exactly as if the
  /// agent's turn had just ended with that commit. Otherwise the agent gets a
  /// short nudge, and its next turn end runs the usual new-commit check — so a
  /// second turn without a commit parks the loop again.
  func reduceReviewLoopResumeHeadResolved(
    state: inout State,
    id: AgentSession.ID,
    headSHA: String?
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      loop.phase == .needsDecision,
      loop.pausedDuringFix
    else { return .none }

    updateReviewLoop(state: &state, sessionID: id) { updated in
      updated.phase = .fixing
      updated.escalationReason = nil
      updated.pausedDuringFix = false
      updated.commitlessTurnCount = 0
    }
    if let headSHA, !headSHA.isEmpty, !Self.isSameRevision(headSHA, loop.lastReviewedSHA) {
      return reduceReviewLoopImplementationHeadResolved(state: &state, id: id, headSHA: headSHA)
    }

    let primaryTabID = TerminalTabID(rawValue: session.primaryTerminalID)
    guard terminalClient.tabExists(session.worktreeID, primaryTabID) else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The implementation terminal is no longer running."
      )
    }
    let prompt = Self.resumeFixRoundPrompt(
      pullRequests: loop.reviewSubject,
      round: loop.round
    )
    return .run { _ in
      await terminalClient.send(
        .sendPrompt(worktreeID: session.worktreeID, tabID: primaryTabID, text: prompt)
      )
    }
  }

  func reduceStopReviewLoop(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == id }),
        sessions[index].reviewLoop != nil
      else { return }
      sessions[index].reviewLoop?.phase = .stopped
      sessions[index].reviewLoop?.pausedDuringFix = false
      sessions[index].reviewLoop?.escalationReason = "Stopped by user."
      sessions[index].reviewLoop?.updatedAt = now
    }
    return .none
  }

  private func reduceReviewerTurnEnded(
    state: inout State,
    session: AgentSession,
    loop: ReviewLoopState,
    message: String
  ) -> Effect<Action> {
    if loop.phase == .diagnosing {
      let summary = Self.capped(message, limit: 2_000)
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .needsDecision
        updated.lastSummary = summary
        updated.lastReport = Self.capped(message, limit: Self.maximumStoredReviewReportLength)
        updated.escalationReason = "The architecture diagnosis is ready for your decision."
      }
      return presentReviewLoopDecision(
        state: &state,
        sessionID: session.id,
        reason: "The architecture diagnosis is ready. Open the reviewer, change scope, continue one round, or stop."
      )
    }
    if loop.phase == .conferring {
      return reduceReviewerReplied(state: &state, session: session, loop: loop, message: message)
    }
    guard loop.phase == .reviewing else { return .none }
    guard let report = ReviewLoopReportParser.parse(message) else {
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.lastReport = Self.capped(message, limit: Self.maximumStoredReviewReportLength)
      }
      return escalateReviewLoop(
        state: &state,
        sessionID: session.id,
        reason: "Codex finished without a valid SUPACOOL_REVIEW_RESULT payload. "
          + "Supacool paused rather than guessing."
      )
    }
    if let expectedSHA = loop.expectedReviewSHA, !Self.isSameRevision(report.reviewedSHA, expectedSHA) {
      return escalateReviewLoop(
        state: &state,
        sessionID: session.id,
        reason: "Codex reviewed commit \(report.reviewedSHA), but Supacool expected \(expectedSHA). "
          + "The loop paused to avoid applying stale findings."
      )
    }

    let fingerprint = Self.findingsFingerprint(report.findings)
    let repeatedCount =
      fingerprint == loop.lastFindingsFingerprint && !report.findings.isEmpty
      ? loop.repeatedFindingsCount + 1
      : 0
    let warning = loop.round >= Self.reviewLoopWarningRound || repeatedCount > 0
    updateReviewLoop(state: &state, sessionID: session.id) { updated in
      updated.expectedReviewSHA = nil
      // Keep the canonical form when the reviewer echoed the expected commits
      // with its own decoration, so the next no-new-commit check compares like
      // with like.
      updated.lastReviewedSHA = loop.expectedReviewSHA ?? report.reviewedSHA
      updated.lastSummary = report.summary
      updated.lastReport = Self.capped(message, limit: Self.maximumStoredReviewReportLength)
      updated.lastFindingsFingerprint = fingerprint
      updated.repeatedFindingsCount = repeatedCount
      updated.convergenceWarning = warning
    }

    let postReview = postReviewToPullRequests(
      loop: loop,
      revision: loop.expectedReviewSHA ?? report.reviewedSHA,
      title: "Review round \(loop.round) of \(loop.maximumRounds)",
      report: report
    )
    return .merge(postReview, reduceReviewVerdict(state: &state, session: session, loop: loop, report: report))
  }

  private func reduceReviewVerdict(
    state: inout State,
    session: AgentSession,
    loop: ReviewLoopState,
    report: ReviewLoopReport
  ) -> Effect<Action> {
    switch report.verdict {
    case .pass:
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .passed
        updated.escalationReason = nil
      }
      return .none

    case .blocked:
      // Route blocked reviews straight to the primary chat so the agent checks
      // the findings against the code, lays out options with a recommendation,
      // and waits for the user's answer. The next pushed commit continues the
      // loop automatically — no floating decision popup needed.
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .fixing
        updated.pausedDuringFix = false
        updated.escalationReason = nil
      }
      return sendFixPrompt(state: &state, session: session, loop: loop, report: report)

    case .changes:
      guard loop.round < loop.maximumRounds else {
        return escalateReviewLoop(
          state: &state,
          sessionID: session.id,
          reason: "Round \(loop.round) still found changes after the configured "
            + "\(loop.maximumRounds)-round limit. The scope or architecture may be wrong."
        )
      }
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .fixing
        updated.escalationReason = nil
      }
      return sendFixPrompt(state: &state, session: session, loop: loop, report: report)
    }
  }

  /// "Ask reviewer": the implementer pushed back or asked something during a
  /// fix round. Send its last message to the reviewer and wait for the answer.
  /// The round stays open; a paused decision is answered by this.
  func reduceAskReviewLoopReviewer(state: inout State, id: AgentSession.ID) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == id }),
      let loop = session.reviewLoop,
      loop.canAskReviewer,
      let agentMessage = loop.lastAgentMessage,
      let reviewerID = loop.reviewerTerminalID
    else { return .none }
    guard terminalClient.tabExists(session.worktreeID, TerminalTabID(rawValue: reviewerID)) else {
      return escalateReviewLoop(
        state: &state,
        sessionID: id,
        reason: "The reviewer terminal is no longer running."
      )
    }
    updateReviewLoop(state: &state, sessionID: id) { updated in
      updated.phase = .conferring
      updated.pausedDuringFix = false
      updated.commitlessTurnCount = 0
      updated.escalationReason = nil
    }
    let prompt = Self.reviewerReplyPrompt(
      pullRequests: loop.reviewSubject,
      round: loop.round,
      reviewedSHA: loop.lastReviewedSHA,
      previousFindings: loop.lastFindings,
      agentMessage: agentMessage
    )
    let postReply = postCommentToPullRequests(
      loop: loop,
      title: "Implementer's reply to review round \(loop.round)",
      body: agentMessage
    )
    return .merge(
      postReply,
      .run { _ in
        await terminalClient.send(
          .sendPrompt(
            worktreeID: session.worktreeID,
            tabID: TerminalTabID(rawValue: reviewerID),
            text: prompt
          )
        )
      }
    )
  }

  /// The reviewer answered the implementer. Its reply uses the same handoff
  /// block: `pass` withdraws every finding and the loop passes; `changes`
  /// carries the answer and the findings that still stand back to the
  /// implementer in the same round; `blocked` routes directly to the
  /// implementer chat so it can lay out options and wait for the user's answer.
  private func reduceReviewerReplied(
    state: inout State,
    session: AgentSession,
    loop: ReviewLoopState,
    message: String
  ) -> Effect<Action> {
    guard let report = ReviewLoopReportParser.parse(message) else {
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.lastReport = Self.capped(message, limit: Self.maximumStoredReviewReportLength)
      }
      return escalateReviewLoop(
        state: &state,
        sessionID: session.id,
        reason: "The reviewer answered the agent without a valid SUPACOOL_REVIEW_RESULT payload. "
          + "Supacool paused rather than guessing."
      )
    }
    updateReviewLoop(state: &state, sessionID: session.id) { updated in
      updated.lastSummary = report.summary
      updated.lastReport = Self.capped(message, limit: Self.maximumStoredReviewReportLength)
      updated.lastFindingsFingerprint = Self.findingsFingerprint(report.findings)
      updated.lastAgentMessage = nil
    }
    let postReview = postReviewToPullRequests(
      loop: loop,
      revision: loop.lastReviewedSHA,
      title: "Reviewer's answer, round \(loop.round)",
      report: report
    )
    return .merge(postReview, reduceReviewerReplyVerdict(state: &state, session: session, loop: loop, report: report))
  }

  private func reduceReviewerReplyVerdict(
    state: inout State,
    session: AgentSession,
    loop: ReviewLoopState,
    report: ReviewLoopReport
  ) -> Effect<Action> {
    switch report.verdict {
    case .pass:
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .passed
        updated.escalationReason = nil
      }
      return .none

    case .blocked:
      // Route blocked reviews straight to the primary chat so the agent checks
      // the findings against the code, lays out options with a recommendation,
      // and waits for the user's answer. The next pushed commit continues the
      // loop automatically — no floating decision popup needed.
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .fixing
        updated.pausedDuringFix = false
        updated.escalationReason = nil
      }
      return sendFixPrompt(state: &state, session: session, loop: loop, report: report)

    case .changes:
      updateReviewLoop(state: &state, sessionID: session.id) { updated in
        updated.phase = .fixing
        updated.escalationReason = nil
      }
      guard
        terminalClient.tabExists(
          session.worktreeID,
          TerminalTabID(rawValue: session.primaryTerminalID)
        )
      else {
        return escalateReviewLoop(
          state: &state,
          sessionID: session.id,
          reason: "The implementation terminal is no longer running."
        )
      }
      let prompt = Self.reviewerAnswerPrompt(
        pullRequests: loop.reviewSubject,
        round: loop.round,
        report: report
      )
      return .run { _ in
        await terminalClient.send(
          .sendPrompt(
            worktreeID: session.worktreeID,
            tabID: TerminalTabID(rawValue: session.primaryTerminalID),
            text: prompt
          )
        )
      }
    }
  }

  private func sendFixPrompt(
    state: inout State,
    session: AgentSession,
    loop: ReviewLoopState,
    report: ReviewLoopReport
  ) -> Effect<Action> {
    guard
      terminalClient.tabExists(
        session.worktreeID,
        TerminalTabID(rawValue: session.primaryTerminalID)
      )
    else {
      return escalateReviewLoop(
        state: &state,
        sessionID: session.id,
        reason: "The implementation terminal is no longer running."
      )
    }

    updateReviewLoop(state: &state, sessionID: session.id) { updated in
      updated.commitlessTurnCount = 0
      updated.lastAgentMessage = nil
    }
    let prompt = Self.implementationPrompt(
      pullRequests: loop.reviewSubject,
      round: loop.round,
      report: report
    )
    return .run { _ in
      await terminalClient.send(
        .sendPrompt(
          worktreeID: session.worktreeID,
          tabID: TerminalTabID(rawValue: session.primaryTerminalID),
          text: prompt
        )
      )
    }
  }

  private func updateReviewLoop(
    state: inout State,
    sessionID: AgentSession.ID,
    update: (inout ReviewLoopState) -> Void
  ) {
    let now = date.now
    state.$sessions.withLock { sessions in
      guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
        var loop = sessions[index].reviewLoop
      else { return }
      update(&loop)
      loop.updatedAt = now
      sessions[index].reviewLoop = loop
    }
  }

  /// Parks the loop for the user. `pausedDuringFix` marks a fix round that is
  /// still open, so the decision can offer to resume it.
  private func escalateReviewLoop(
    state: inout State,
    sessionID: AgentSession.ID,
    reason: String,
    pausedDuringFix: Bool = false
  ) -> Effect<Action> {
    updateReviewLoop(state: &state, sessionID: sessionID) { loop in
      loop.phase = .needsDecision
      loop.convergenceWarning = true
      loop.escalationReason = reason
      loop.pausedDuringFix = pausedDuringFix
    }
    return presentReviewLoopDecision(state: &state, sessionID: sessionID, reason: reason)
  }

  /// The decision itself is the loop's `.needsDecision` phase — the stack
  /// renders it from there, never blocking the window. This only makes sure
  /// a fresh escalation shows even if an earlier one was put off with
  /// "Later". Without an armed loop there is nothing to decide, so the reason
  /// becomes a tray notice instead.
  private func presentReviewLoopDecision(
    state: inout State,
    sessionID: AgentSession.ID,
    reason: String
  ) -> Effect<Action> {
    guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
    guard session.reviewLoop != nil else {
      let kind = TrayCardKind.reviewLoopUnavailable(
        sessionID: sessionID,
        displayName: session.displayName,
        message: reason
      )
      if !state.trayCards.contains(where: { $0.kind == kind }) {
        state.trayCards.append(TrayCard(id: uuid(), kind: kind))
      }
      return .none
    }
    state.snoozedReviewDecisionIDs.remove(sessionID)
    return .none
  }
}

extension BoardFeature.State {
  /// Every review decision waiting on the user, newest first, minus the ones
  /// put off with "Later". Derived from the persisted loop phase, so no
  /// decision can be overwritten by another and all survive a relaunch.
  var pendingReviewDecisions: [AgentSession] {
    sessions
      .filter { session in
        session.reviewLoop?.phase == .needsDecision && !snoozedReviewDecisionIDs.contains(session.id)
      }
      .sorted { lhs, rhs in
        (lhs.reviewLoop?.updatedAt ?? .distantPast) > (rhs.reviewLoop?.updatedAt ?? .distantPast)
      }
  }
}

extension BoardFeature.Action {
  /// The action that answers a parked decision with `choice`.
  static func reviewDecision(_ choice: ReviewDecisionChoice, sessionID: AgentSession.ID) -> Self {
    switch choice {
    case .resumeRound:
      .resumeReviewLoopRound(id: sessionID)
    case .askReviewer:
      .askReviewLoopReviewer(id: sessionID)
    case .sendFindings(let additionalRounds), .rereview(let additionalRounds):
      .continueReviewLoop(id: sessionID, additionalRounds: additionalRounds)
    }
  }
}

extension BoardFeature {
  nonisolated static let defaultReviewLoopMaximumRounds = 5
  /// The larger of the two continue grants offered at a decision point.
  nonisolated static let reviewLoopMultiRoundGrant = 3
  nonisolated static let reviewLoopWarningRound = 3
  nonisolated static let maximumStoredReviewReportLength = 12_000

  nonisolated static func actionablePullRequestURL(
    in session: AgentSession,
    excluding watchedKeys: Set<String> = []
  ) -> String? {
    actionablePullRequestURLs(in: session, excluding: watchedKeys).first
  }

  /// Every PR on the session that a review can act on: open, draft, or not
  /// yet resolved. Merged and closed PRs are history, not review subjects.
  /// `watchedKeys` drops PRs another session owns.
  nonisolated static func actionablePullRequestURLs(
    in session: AgentSession,
    excluding watchedKeys: Set<String> = []
  ) -> [String] {
    session.reviewablePullRequests(excluding: watchedKeys).compactMap { reference in
      guard case .pullRequest(let owner, let repo, let number, _, _) = reference else { return nil }
      return "https://github.com/\(owner)/\(repo)/pull/\(number)"
    }
  }

  // MARK: - Mirroring the loop onto the PRs

  /// Submits the reviewer's verdict as a GitHub review on every PR, pinned to
  /// the commit it reviewed, so the PR carries the reviewer/implementer
  /// conversation. Fire-and-forget: a failed post never stalls the loop.
  func postReviewToPullRequests(
    loop: ReviewLoopState,
    revision: String?,
    title: String,
    report: ReviewLoopReport
  ) -> Effect<Action> {
    let pullRequests = loop.pullRequestURLs.compactMap { ParsedPullRequestURL.firstMatch(in: $0) }
    guard !pullRequests.isEmpty else { return .none }
    let shas = Self.fullCommitSHAs(in: revision ?? "")
    guard shas.count == pullRequests.count else {
      reviewLoopLogger.warning("Not posting the review: \(shas.count) commits for \(pullRequests.count) PRs")
      return .none
    }
    let event = report.verdict == .pass ? "APPROVE" : "REQUEST_CHANGES"
    let body = Self.pullRequestReviewBody(title: title, report: report)
    return .run { [supacoolGithubPR] _ in
      for (pullRequest, sha) in zip(pullRequests, shas) {
        do {
          try await supacoolGithubPR.postReview(
            pullRequest.owner, pullRequest.repo, pullRequest.number, sha, event, body)
        } catch {
          // GitHub refuses APPROVE / REQUEST_CHANGES on your own PR; keep the record as a comment.
          do {
            try await supacoolGithubPR.postReview(
              pullRequest.owner, pullRequest.repo, pullRequest.number, sha, "COMMENT", body)
          } catch {
            reviewLoopLogger.warning(
              "Could not post the review to \(pullRequest.dedupeKey): \(error.localizedDescription)")
          }
        }
      }
    }
  }

  /// Posts an implementer message to every PR of the loop as a conversation comment.
  func postCommentToPullRequests(loop: ReviewLoopState, title: String, body: String?) -> Effect<Action> {
    let message = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let pullRequests = loop.pullRequestURLs.compactMap { ParsedPullRequestURL.firstMatch(in: $0) }
    guard !message.isEmpty, !pullRequests.isEmpty else { return .none }
    let comment = Self.capped("**\(title)**\n\n\(message)", limit: Self.maximumPullRequestCommentLength)
    return .run { [supacoolGithubPR] _ in
      for pullRequest in pullRequests {
        do {
          try await supacoolGithubPR.postComment(pullRequest.owner, pullRequest.repo, pullRequest.number, comment)
        } catch {
          reviewLoopLogger.warning(
            "Could not post a comment to \(pullRequest.dedupeKey): \(error.localizedDescription)")
        }
      }
    }
  }

  /// GitHub rejects bodies over 65,536 characters.
  nonisolated static let maximumPullRequestCommentLength = 60_000

  nonisolated static func pullRequestReviewBody(title: String, report: ReviewLoopReport) -> String {
    let findings = report.findings.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    let body = """
      **\(title): \(report.verdict.rawValue)**

      \(report.summary)

      \(findings.isEmpty ? "No findings." : findings)
      """
    return capped(body, limit: maximumPullRequestCommentLength)
  }

  /// Full 40-character SHAs in the order they appear: one per PR, in PR order.
  nonisolated static func fullCommitSHAs(in revision: String) -> [String] {
    revision.lowercased()
      .split(whereSeparator: { !$0.isHexDigit })
      .filter { $0.count == 40 }
      .map(String.init)
  }

  nonisolated static func initialReviewerPrompt(
    pullRequestURLs: [String],
    round: Int,
    maximumRounds: Int
  ) -> String {
    reviewerPrompt(
      pullRequestURLs: pullRequestURLs,
      expectedSHA: pullRequestURLs.count > 1
        ? "the head commit of each PR on GitHub"
        : "the PR head commit on GitHub",
      round: round,
      maximumRounds: maximumRounds,
      previousSummary: nil
    )
  }

  nonisolated static func rereviewPrompt(
    pullRequestURLs: [String],
    headSHA: String,
    round: Int,
    maximumRounds: Int,
    previousSummary: String?,
    previousFindings: [String] = [],
    implementerNotes: String? = nil
  ) -> String {
    reviewerPrompt(
      pullRequestURLs: pullRequestURLs,
      expectedSHA: headSHA,
      round: round,
      maximumRounds: maximumRounds,
      previousSummary: previousSummary,
      previousFindings: previousFindings,
      implementerNotes: implementerNotes
    )
  }

  /// How far "continue one round" extends the budget: always at least one
  /// round beyond both the configured maximum and the round we are on.
  /// The round limit after the user grants `additionalRounds` more rounds.
  ///
  /// Anchored on the *current* round as well as the old limit, so a grant is
  /// always worth its full length even when the loop already ran past its limit.
  nonisolated static func extendedMaximumRounds(
    for loop: ReviewLoopState,
    additionalRounds: Int = 1
  ) -> Int {
    let granted = max(1, additionalRounds)
    return max(loop.maximumRounds + granted, loop.round + granted)
  }

  nonisolated static func reviewerPrompt(
    pullRequestURLs: [String],
    expectedSHA: String,
    round: Int,
    maximumRounds: Int,
    previousSummary: String?,
    previousFindings: [String] = [],
    implementerNotes: String? = nil
  ) -> String {
    // The implementer's closing message travels with the commit. Without it
    // the reviewer re-reads a diff blind, re-raises findings the agent
    // explained away, and the loop stalls on the same points every round.
    let notes =
      implementerNotes.flatMap { notes -> String? in
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
          ? nil
          : "\nThe implementation agent's notes on this commit. Verify each claim; where it says a finding is "
            + "invalid, decide that yourself and say so:\n\(trimmed)\n"
      } ?? ""
    let prior =
      previousSummary.map {
        "\nPrevious round summary (verify it; do not repeat resolved points):\n\($0)\n"
      } ?? ""
    let priorFindings =
      previousFindings.isEmpty
      ? ""
      : "\nPrevious round findings — say for each one whether it is now resolved:\n"
        + previousFindings.enumerated().map { "\($0.offset + 1). \($0.element)" }
        .joined(separator: "\n") + "\n"
    let pullRequestList =
      pullRequestURLs.isEmpty
      ? "- the current pull request"
      : pullRequestURLs.map { "- \($0)" }.joined(separator: "\n")
    // Several PRs get one findings section each, headed by the PR, so the
    // implementer knows where every finding lives. The parser carries the
    // heading onto each finding.
    let findingsTemplate =
      pullRequestURLs.count > 1
      ? pullRequestURLs.map { url in
        "### \(pullRequestSectionTitle(for: url))\n1. [P1] Finding, with file:line."
      }.joined(separator: "\n\n")
      : "1. [P1] Finding, with file:line."
    let scope = pullRequestURLs.count > 1 ? "them individually, and as one piece of work" : "it"
    // Several PRs are one revision: every head, in PR order. The reviewer
    // names each, so a round cannot pass on part of the change set.
    let commitScope =
      pullRequestURLs.count > 1
      ? "Review exactly the PR head commits, one per PR in the order listed"
      : "Review exactly the PR commit"
    let commitTemplate =
      pullRequestURLs.count > 1
      ? "`full git SHA of each PR head, in the order listed, comma separated`"
      : "`full git SHA`"
    return """
      Please review \(scope):
      \(pullRequestList)

      This is round \(round) of \(maximumRounds). \(commitScope) (expected \(expectedSHA)).
      Check that the change reaches its goal, architecturally and technically: correctness, regressions, security,
      data loss, concurrency, missing tests. Skip style nits. Read-only: do not edit, commit, or push.
      If findings share one architectural or scope problem, say blocked instead of listing local fixes.
      \(prior)\(priorFindings)\(notes)
      Tag each finding: [P0] must fix before merge, [P1] should fix, [P2] nice to have.
      End your FINAL message with exactly this block:

      SUPACOOL_REVIEW_RESULT
      Verdict: pass|changes|blocked
      Reviewed commit: \(commitTemplate)

      ## Summary
      One or two sentences.

      ## Findings
      \(findingsTemplate)
      SUPACOOL_REVIEW_RESULT_END

      pass = no findings (write `1. No findings.`), changes = fixes remain, blocked = a human must decide.
      """
  }

  /// `PR #42` for a GitHub PR URL; the URL itself for anything else.
  nonisolated static func pullRequestSectionTitle(for url: String) -> String {
    guard let number = url.split(separator: "/").last, number.allSatisfy(\.isNumber) else { return url }
    return "PR #\(number)"
  }

  nonisolated static func implementationPrompt(
    pullRequests: String,
    round: Int,
    report: ReviewLoopReport
  ) -> String {
    let findings = report.findings.enumerated().map { index, finding in
      "\(index + 1). \(finding)"
    }.joined(separator: "\n")
    if report.verdict == .blocked {
      // A blocked verdict asks the user for a decision. The agent's job is to
      // lay out the options once in chat and wait for the user's answer, not
      // to change code prematurely.
      let findingsBlock = findings.isEmpty ? "" : "\nFindings:\n\(findings)"
      return """
        Review round \(round) for \(pullRequests) is blocked at \(report.reviewedSHA): the reviewer says the
        architecture or scope needs a decision from the user. Check each finding against the code. Then give the user
        a short list of options with your recommendation, and wait for the answer. Do not change code before the user
        decides. After the decision, implement it, add or update tests, then commit and push the result.

        Reviewer summary: \(report.summary)\(findingsBlock)
        """
    }
    return """
      Review round \(round) for \(pullRequests) requested changes at \(report.reviewedSHA).
      Address every actionable finding below. Keep the fix within the ticket's intended scope, add or update tests,
      then commit and push the result. If a finding is invalid or exposes an architectural decision you cannot make,
      stop and explain that clearly instead of making speculative changes.
      End your turn with a short note for the reviewer: what you changed for each finding, and which findings you
      left alone and why. The reviewer reads that note together with your commit.

      Reviewer summary: \(report.summary)
      Findings:
      \(findings)
      """
  }

  nonisolated static func resumeFixRoundPrompt(pullRequests: String, round: Int) -> String {
    """
    Review round \(round) for \(pullRequests) is still open: your last turn ended without a new commit.
    Continue addressing that round's findings. Keep the fix within the ticket's intended scope, then commit and
    push the result. If a finding is invalid or needs a decision you cannot make, say so clearly and stop.
    """
  }

  nonisolated static func reviewerReplyPrompt(
    pullRequests: String,
    round: Int,
    reviewedSHA: String?,
    previousFindings: [String],
    agentMessage: String
  ) -> String {
    let findings =
      previousFindings.isEmpty
      ? "(no stored findings)"
      : previousFindings.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    return """
      The implementation agent replied to your round \(round) findings for \(pullRequests) instead of committing,
      and the user asked you to weigh in.
      Answer it as the reviewer. Do not edit files, commit, push, or start a new review pass. Read the code only where
      the reply makes you doubt a finding.

      Your round \(round) findings:
      \(findings)

      The agent's reply:
      \(agentMessage)

      If the agent proposed options or asked which approach to take, pick the option you prefer and explain briefly why
      — the user is asking for your recommendation so the agent can proceed directly.
      For each finding, decide: it stands (say why, concretely), it is withdrawn, or it changes (state the new
      finding). Answer every question the agent asked. Keep it short; your answer goes straight back to the agent so
      it can implement and continue the round.

      Your FINAL message must be this exact Markdown structure, including both boundary markers:

      SUPACOOL_REVIEW_RESULT
      Verdict: pass|changes|blocked
      Reviewed commit: `\(reviewedSHA ?? "the commit you reviewed in round \(round)")`

      ## Summary

      Your answer to the agent (including your chosen option, if options were proposed).

      ## Findings

      1. [P1] Each finding that still stands or changed, keeping its PR prefix and P0/P1/P2 tag.
      SUPACOOL_REVIEW_RESULT_END

      Use pass when every finding is withdrawn (write `1. No findings.`), changes when the agent should proceed with
      your preferred option or remaining findings, and blocked only when a product or business tradeoff truly cannot
      be decided without the user.
      Do not put anything after SUPACOOL_REVIEW_RESULT_END.
      """
  }

  nonisolated static func reviewerAnswerPrompt(
    pullRequests: String,
    round: Int,
    report: ReviewLoopReport
  ) -> String {
    let findings = report.findings.enumerated().map { index, finding in
      "\(index + 1). \(finding)"
    }.joined(separator: "\n")
    return """
      The reviewer answered your reply in review round \(round) for \(pullRequests). Round \(round) is still open.
      Follow the reviewer's chosen option (if you proposed options) and address every finding that still stands below.
      Keep the fix within the ticket's intended scope, add or update tests, then commit and push the result.
      If you still disagree or a product decision is truly needed from the user, say so clearly and stop.

      Reviewer's answer: \(report.summary)
      Findings that stand:
      \(findings)
      """
  }

  nonisolated static func diagnosisPrompt(loop: ReviewLoopState) -> String {
    """
    Pause ordinary line-by-line review. Diagnose why this review loop is not converging after \(loop.round) rounds.
    Group repeated findings by common root cause and decide whether the architecture, scope boundary, or review
    standard is wrong. Recommend the smallest simplifying boundary or scope cut. Do not edit files. End with a
    concise decision memo for the user; this is one bounded diagnostic pass and must not start another review.

    Latest summary: \(loop.lastSummary ?? "Unavailable")
    Latest report: \(capped(loop.lastReport ?? "Unavailable", limit: 6_000))
    """
  }

  nonisolated static func findingsFingerprint(_ findings: [String]) -> String? {
    let normalized =
      findings
      .map { $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
      .sorted()
      .joined(separator: "\n")
    guard !normalized.isEmpty else { return nil }
    let digest = SHA256.hash(data: Data(normalized.utf8))
    return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  nonisolated static func capped(_ value: String, limit: Int) -> String {
    String(value.prefix(limit))
  }
}
