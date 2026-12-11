import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Testing

@testable import Supacool

@MainActor
extension BoardFeatureTests {
  @Test(.dependencies) func reviewLoopStartCreatesCollapsedCodexTerminal() async throws {
    let reviewerID = UUID(uuidString: "00000000-0000-0000-0000-000000000042")!
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let session = reviewLoopSession()
    let repository = reviewLoopRepository()
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.uuid = .constant(reviewerID)
      $0.date = .constant(now)
      $0.terminalClient.tabExists = { _, _ in true }
      $0.terminalClient.send = { command in
        commands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.startReviewLoop(id: session.id, repositories: [repository]))
    await store.finish()

    let updated = try #require(store.state.sessions.first)
    #expect(updated.reviewLoop?.reviewerTerminalID == reviewerID)
    #expect(updated.reviewLoop?.phase == .reviewing)
    #expect(updated.reviewLoop?.round == 1)
    #expect(updated.terminals.last?.id == reviewerID)
    #expect(updated.terminals.last?.agent == .codex)
    guard case .createTabWithInput(_, let input, false, reviewerID) = try #require(commands.value.first)
    else {
      Issue.record("Expected a Codex reviewer tab command")
      return
    }
    #expect(input.contains("SUPACOOL_REVIEW_RESULT"))
    #expect(input.contains("## Findings"))
    #expect(input.contains("SUPACOOL_REVIEW_RESULT_END"))
    #expect(input.contains("round 1 of 5"))
  }

  @Test(.dependencies) func reviewLoopStartSkipsPullRequestsAnotherSessionOwns() async throws {
    let foreignKey = "pr:acme/widgets#42"
    let owner = AgentSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo-owner",
      agent: .claude,
      initialPrompt: "Open the PR",
      displayName: "Owner",
      references: [.pullRequest(owner: "acme", repo: "widgets", number: 42, state: .open, title: "Fix")],
      pullRequestOwnership: PullRequestOwnershipMarks(created: [foreignKey])
    )
    var watcher = reviewLoopSession()
    watcher.references.append(
      .pullRequest(owner: "acme", repo: "widgets", number: 43, state: .open, title: "Follow-up")
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [owner, watcher] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
      $0.terminalClient.tabExists = { _, _ in true }
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.startReviewLoop(id: watcher.id, repositories: [reviewLoopRepository()]))
    await store.finish()

    let loop = try #require(store.state.sessions.first { $0.id == watcher.id }?.reviewLoop)
    #expect(loop.pullRequestURLs == ["https://github.com/acme/widgets/pull/43"])
  }

  @Test(.dependencies) func reviewLoopDoesNotStartWhenEveryPullRequestIsForeign() async throws {
    let owner = AgentSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo-owner",
      agent: .claude,
      initialPrompt: "Open the PR",
      displayName: "Owner",
      references: [.pullRequest(owner: "acme", repo: "widgets", number: 42, state: .open, title: "Fix")],
      pullRequestOwnership: PullRequestOwnershipMarks(created: ["pr:acme/widgets#42"])
    )
    let watcher = reviewLoopSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [owner, watcher] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.tabExists = { _, _ in true }
      $0.terminalClient.send = { _ in Issue.record("No reviewer may start on a foreign PR") }
    }

    await store.send(.startReviewLoop(id: watcher.id, repositories: [reviewLoopRepository()]))
    #expect(store.state.sessions.first { $0.id == watcher.id }?.reviewLoop == nil)
  }

  @Test(.dependencies) func reviewLoopRoutesRequestedChangesToImplementer() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(reviewerTerminalID: reviewerID)
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(
          verdict: "changes",
          sha: "abc123",
          summary: "One correctness issue remains.",
          findings: ["Handle an empty response before indexing."]
        )
      )
    )
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    #expect(loop.lastReviewedSHA == "abc123")
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected findings to be sent to the implementation terminal")
      return
    }
    #expect(tabID.rawValue == session.primaryTerminalID)
    #expect(prompt.contains("Handle an empty response before indexing."))
  }

  @Test(.dependencies) func reviewLoopAdvancesOnlyAfterANewCommit() async throws {
    let reviewerID = UUID()
    let loop = ReviewLoopState(
      reviewerTerminalID: reviewerID,
      phase: .fixing,
      lastReviewedSHA: "old-sha"
    )
    let session = reviewLoopSession(loop: loop)
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      ._reviewLoopImplementationHeadResolved(id: session.id, headSHA: "new-sha")
    )
    await store.finish()

    let updated = try #require(store.state.sessions.first?.reviewLoop)
    #expect(updated.phase == .reviewing)
    #expect(updated.round == 2)
    #expect(updated.expectedReviewSHA == "new-sha")
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the new commit to be sent to the reviewer")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("expected new-sha"))
  }

  @Test(.dependencies) func reviewLoopPausesOnStaleReviewOutput() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        round: 2,
        expectedReviewSHA: "new-sha",
        lastReviewedSHA: "old-sha"
      )
    )
    let store = reviewLoopStore(session: session)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(verdict: "pass", sha: "old-sha")
      )
    )

    let updated = try #require(store.state.sessions.first?.reviewLoop)
    #expect(updated.phase == .needsDecision)
    #expect(updated.escalationReason?.contains("stale findings") == true)
    #expect(store.state.pendingReviewDecisions.map(\.id) == [session.id])
  }

  @Test(.dependencies) func reviewLoopHardStopsAtConfiguredRoundLimit() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        round: 5,
        maximumRounds: 5,
        lastReviewedSHA: "previous-sha"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(
          verdict: "changes",
          sha: "current-sha",
          findings: ["The same architectural boundary still leaks."]
        )
      )
    )

    let updated = try #require(store.state.sessions.first?.reviewLoop)
    #expect(updated.phase == .needsDecision)
    #expect(updated.convergenceWarning)
    #expect(store.state.pendingReviewDecisions.map(\.id) == [session.id])
    #expect(commands.value.isEmpty)
  }

  @Test(.dependencies) func continueAfterBlockedRoutesFindingsToImplementer() async throws {
    let reviewerID = UUID()
    let report = reviewReport(
      verdict: "blocked",
      sha: "abc123",
      summary: "The frontend duplicates the backend resolver.",
      findings: ["Expose the backend-resolved dataset identity instead."]
    )
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 1,
        maximumRounds: 5,
        lastReviewedSHA: "abc123",
        lastSummary: "The frontend duplicates the backend resolver.",
        lastReport: report,
        escalationReason: "The frontend duplicates the backend resolver."
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(.continueReviewLoop(id: session.id, additionalRounds: 1))
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    #expect(loop.round == 1)
    #expect(loop.maximumRounds == 6)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the blocked findings to reach the implementation terminal")
      return
    }
    #expect(tabID.rawValue == session.primaryTerminalID)
    #expect(prompt.contains("Expose the backend-resolved dataset identity instead."))
  }

  @Test(.dependencies) func continueWithAMultiRoundGrantExtendsTheBudgetByThatMuch() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 5,
        maximumRounds: 5,
        lastReviewedSHA: "old-sha",
        lastSummary: "Round 5 still found changes."
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "new-sha")

    await store.send(
      .continueReviewLoop(
        id: session.id,
        additionalRounds: BoardFeature.reviewLoopMultiRoundGrant
      )
    )
    await store.receive(\._reviewLoopRereviewHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.round == 6)
    // Round 6 of 8 — three more rounds before the loop must ask again.
    #expect(loop.maximumRounds == 8)
    guard case .sendPrompt(_, _, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the re-review prompt to reach the reviewer")
      return
    }
    #expect(prompt.contains("round 6 of 8"))
  }

  @Test(.dependencies) func continueRefusesToRereviewAnUnchangedCommit() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 2,
        maximumRounds: 5,
        lastReviewedSHA: "same-sha",
        lastReport: "Codex stopped without a handoff block.",
        escalationReason: "Codex finished without a valid SUPACOOL_REVIEW_RESULT payload."
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(
      session: session,
      commands: commands,
      headSHA: "same-sha"
    )

    await store.send(.continueReviewLoop(id: session.id, additionalRounds: 1))
    await store.receive(\._reviewLoopRereviewHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .needsDecision)
    #expect(loop.round == 2)
    #expect(loop.maximumRounds == 5)
    #expect(loop.escalationReason?.contains("Nothing was committed") == true)
    #expect(
      loop.decisionChoices == [
        .rereview(additionalRounds: 1),
        .rereview(additionalRounds: BoardFeature.reviewLoopMultiRoundGrant),
      ]
    )
    #expect(commands.value.isEmpty)
  }

  @Test(.dependencies) func continueRerunsTheReviewerOnceTheCommitMoved() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 2,
        maximumRounds: 5,
        lastReviewedSHA: "old-sha",
        lastSummary: "The handoff never parsed.",
        lastReport: "Codex stopped without a handoff block."
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "new-sha")

    await store.send(.continueReviewLoop(id: session.id, additionalRounds: 1))
    await store.receive(\._reviewLoopRereviewHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.round == 3)
    #expect(loop.maximumRounds == 6)
    #expect(loop.expectedReviewSHA == "new-sha")
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the new commit to be sent to the reviewer")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("expected new-sha"))
    #expect(prompt.contains("round 3 of 6"))
  }

  @Test(.dependencies) func rereviewCarriesThePreviousRoundFindings() async throws {
    let reviewerID = UUID()
    let loop = ReviewLoopState(
      reviewerTerminalID: reviewerID,
      phase: .fixing,
      lastReviewedSHA: "old-sha",
      lastSummary: "One correctness issue remains.",
      lastReport: reviewReport(
        verdict: "changes",
        sha: "old-sha",
        summary: "One correctness issue remains.",
        findings: ["Handle an empty response before indexing."]
      )
    )
    let session = reviewLoopSession(loop: loop)
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      ._reviewLoopImplementationHeadResolved(id: session.id, headSHA: "new-sha")
    )
    await store.finish()

    guard case .sendPrompt(_, _, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the new commit to be sent to the reviewer")
      return
    }
    #expect(prompt.contains("Previous round findings"))
    #expect(prompt.contains("1. Handle an empty response before indexing."))
  }

  @Test(.dependencies) func reviewLoopInspectParksTheDecisionAndOpensTheReviewer() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 5,
        maximumRounds: 5,
        escalationReason: "The scope may be wrong."
      )
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
      $0.terminalClient.tabExists = { _, _ in true }
    }
    store.exhaustivity = .off

    await store.send(.openReviewLoopReviewer(id: session.id))

    // Inspecting parks the decision: its card stays in the stack.
    #expect(store.state.pendingReviewDecisions.map(\.id) == [session.id])
    #expect(store.state.focusedSessionID == session.id)
    #expect(store.state.activeTerminalBySession[session.id] == reviewerID)
    #expect(store.state.sessions.first?.reviewLoop?.phase == .needsDecision)
    #expect(store.state.sessions.first?.reviewLoop?.escalationReason == "The scope may be wrong.")
  }

  @Test(.dependencies) func reviewLoopMatchesExactTerminalWhenSessionsShareAWorktree() async throws {
    let firstReviewerID = UUID()
    let secondReviewerID = UUID()
    let first = reviewLoopSession(
      id: UUID(),
      loop: ReviewLoopState(reviewerTerminalID: firstReviewerID)
    )
    let second = reviewLoopSession(
      id: UUID(),
      loop: ReviewLoopState(reviewerTerminalID: secondReviewerID)
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [first, second] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
    }
    store.exhaustivity = .off

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: second.worktreeID,
        tabID: secondReviewerID,
        surfaceID: secondReviewerID,
        agent: "codex",
        message: reviewReport(verdict: "pass", sha: "second-sha")
      )
    )

    #expect(store.state.sessions[0].reviewLoop?.phase == .reviewing)
    #expect(store.state.sessions[0].reviewLoop?.lastReviewedSHA == nil)
    #expect(store.state.sessions[1].reviewLoop?.phase == .passed)
    #expect(store.state.sessions[1].reviewLoop?.lastReviewedSHA == "second-sha")
  }

  @Test(.dependencies) func quietFixTurnsStayInFixingAndContinueOnCommit() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .fixing,
        round: 1,
        lastReviewedSHA: "same-sha",
        lastReport: reviewReport(verdict: "changes", sha: "same-sha", findings: ["Fix the race."])
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    // Back-and-forth chat turns (questions, options, CI checks) never pop up a
    // decision card — the loop waits quietly in `.fixing` for a pushed commit.
    for quietTurn in 1...5 {
      await store.send(._reviewLoopImplementationHeadResolved(id: session.id, headSHA: "same-sha"))
      let loop = try #require(store.state.sessions.first?.reviewLoop)
      #expect(loop.phase == .fixing)
      #expect(!loop.pausedDuringFix)
      #expect(loop.commitlessTurnCount == quietTurn)
      #expect(store.state.pendingReviewDecisions.isEmpty)
    }
    #expect(commands.value.isEmpty)

    // Once the user answers and the agent pushes, the loop continues automatically.
    await store.send(._reviewLoopImplementationHeadResolved(id: session.id, headSHA: "new-sha"))
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.round == 2)
    #expect(loop.expectedReviewSHA == "new-sha")
    #expect(loop.commitlessTurnCount == 0)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected re-review prompt on the reviewer terminal")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("expected new-sha"))
  }

  @Test(.dependencies) func blockedVerdictRoutesDirectlyToChatAndContinuesOnCommit() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .reviewing,
        round: 1,
        maximumRounds: 5
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "decided-sha")

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(
          verdict: "blocked",
          sha: "abc123",
          summary: "Needs a human decision on dataset sharing scope.",
          findings: ["[P1] Decide whether object-type editor shares are in scope."]
        )
      )
    )
    await store.finish()

    let afterBlocked = try #require(store.state.sessions.first?.reviewLoop)
    #expect(afterBlocked.phase == .fixing)
    #expect(afterBlocked.maximumRounds == 5)
    #expect(store.state.pendingReviewDecisions.isEmpty)
    guard case .sendPrompt(_, let fixTabID, let fixPrompt) = try #require(commands.value.first) else {
      Issue.record("Expected blocked findings to go straight to the primary chat terminal")
      return
    }
    #expect(fixTabID.rawValue == session.primaryTerminalID)
    #expect(fixPrompt.contains("is blocked at abc123"))
    #expect(fixPrompt.contains("wait for the answer"))
    #expect(fixPrompt.contains("Decide whether object-type editor shares are in scope."))

    // User answers in chat; agent implements and pushes -> loop continues to round 2.
    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: session.primaryTerminalID,
        agent: "claude",
        message: "Implemented option A and pushed."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    let afterCommit = try #require(store.state.sessions.first?.reviewLoop)
    #expect(afterCommit.phase == .reviewing)
    #expect(afterCommit.round == 2)
    #expect(afterCommit.expectedReviewSHA == "decided-sha")
    #expect(commands.value.count == 2)
  }

  @Test(.dependencies) func pausedFixLoopAutoContinuesWhenNewCommitLands() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 1,
        lastReviewedSHA: "old-sha",
        pausedDuringFix: true
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "new-sha")

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: session.primaryTerminalID,
        agent: "claude",
        message: "Pushed the fix."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(!loop.pausedDuringFix)
    #expect(loop.round == 2)
    #expect(store.state.pendingReviewDecisions.isEmpty)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected re-review prompt once a new commit landed")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("expected new-sha"))
  }

  @Test(.dependencies) func implementationTurnEndKeepsTheAgentMessage() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        phase: .fixing,
        lastReviewedSHA: "old-sha"
      )
    )
    let store = reviewLoopStore(session: session, headSHA: "old-sha")

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: UUID(),
        agent: "claude",
        message: "Verification is running; I commit and push once it is green."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    #expect(loop.lastAgentMessage == "Verification is running; I commit and push once it is green.")
    #expect(loop.commitlessTurnCount == 1)
  }

  @Test(.dependencies) func aNewCommitCarriesTheAgentNotesToTheReviewer() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .fixing,
        lastReviewedSHA: "old-sha",
        lastAgentMessage: "Fixed 1 and 2. Finding 3 is invalid: the index is bounds-checked two lines up."
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(._reviewLoopImplementationHeadResolved(id: session.id, headSHA: "new-sha"))
    await store.finish()

    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the new commit to be sent to the reviewer")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("The implementation agent's notes on this commit"))
    #expect(prompt.contains("Finding 3 is invalid: the index is bounds-checked two lines up."))
  }

  @Test(.dependencies) func aPassedLoopCanStartOverInTheSameReviewerTerminal() async throws {
    let reviewerID = UUID()
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    var session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        phase: .passed,
        round: 3,
        lastReviewedSHA: "abc123",
        lastSummary: "Clean."
      )
    )
    session.terminals.append(
      SessionTerminal(
        id: reviewerID,
        role: .agent,
        agent: .codex,
        initialPrompt: "review",
        displayName: "Reviewer",
        createdAt: now,
        lastActivityAt: now
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(.startReviewLoop(id: session.id, repositories: [reviewLoopRepository()]))
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.round == 1)
    #expect(loop.reviewerTerminalID == reviewerID)
    #expect(loop.lastReviewedSHA == nil)
    #expect(loop.lastSummary == nil)
    #expect(store.state.sessions.first?.terminals.filter { $0.id == reviewerID }.count == 1)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the fresh review to be sent to the existing reviewer terminal")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("round 1 of 5"))
  }

  @Test(.dependencies) func aStoppedLoopStartsOverOnTheFollowUpPullRequest() async throws {
    let oldReviewerID = UUID()
    let newReviewerID = UUID(uuidString: "00000000-0000-0000-0000-000000000077")!
    var session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: oldReviewerID,
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        phase: .stopped,
        escalationReason: "Reviewer terminal closed by user."
      )
    )
    // #42 merged; the same session opened the follow-up #43. The old
    // reviewer tab is gone, so its terminal is no longer on the session.
    session.references = [
      .pullRequest(owner: "acme", repo: "widgets", number: 42, state: .merged, title: "Fix"),
      .pullRequest(owner: "acme", repo: "widgets", number: 43, state: .open, title: "Follow-up"),
    ]
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.uuid = .constant(newReviewerID)
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
      $0.terminalClient.tabExists = { _, tab in tab.rawValue != oldReviewerID }
      $0.terminalClient.send = { command in commands.withValue { $0.append(command) } }
    }
    store.exhaustivity = .off

    await store.send(.startReviewLoop(id: session.id, repositories: [reviewLoopRepository()]))
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.reviewerTerminalID == newReviewerID)
    #expect(loop.pullRequestURLs == ["https://github.com/acme/widgets/pull/43"])
    #expect(loop.escalationReason == nil)
    guard case .createTabWithInput(_, let input, false, newReviewerID) = try #require(commands.value.first) else {
      Issue.record("Expected a new Codex reviewer tab")
      return
    }
    #expect(input.contains("pull/43"))
    #expect(!input.contains("pull/42"))
  }

  @Test(.dependencies) func aSessionWithSeveralOpenPullRequestsReviewsThemTogether() async throws {
    var session = reviewLoopSession()
    session.references = [
      .pullRequest(owner: "acme", repo: "widgets", number: 42, state: .open, title: "Part 1"),
      .pullRequest(owner: "acme", repo: "widgets", number: 43, state: .draft, title: "Part 2"),
      .pullRequest(owner: "acme", repo: "widgets", number: 41, state: .closed, title: "Abandoned"),
    ]
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)
    store.dependencies.uuid = .constant(UUID())

    await store.send(.startReviewLoop(id: session.id, repositories: [reviewLoopRepository()]))
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(
      loop.pullRequestURLs == [
        "https://github.com/acme/widgets/pull/42",
        "https://github.com/acme/widgets/pull/43",
      ]
    )
    guard case .createTabWithInput(_, let input, _, _) = try #require(commands.value.first) else {
      Issue.record("Expected a Codex reviewer tab")
      return
    }
    #expect(input.contains("as one piece of work"))
    #expect(input.contains("### PR #42"))
    #expect(input.contains("### PR #43"))
    #expect(input.contains("pull/42"))
    #expect(input.contains("pull/43"))
    #expect(!input.contains("pull/41"))
  }

  @Test(.dependencies) func aRunningLoopCannotBeRestarted() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(reviewerTerminalID: UUID(), phase: .fixing, round: 2)
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(.startReviewLoop(id: session.id, repositories: [reviewLoopRepository()]))
    await store.finish()

    #expect(store.state.sessions.first?.reviewLoop?.round == 2)
    #expect(store.state.sessions.first?.reviewLoop?.phase == .fixing)
    #expect(commands.value.isEmpty)
  }

  @Test(.dependencies) func anUnpushedLocalCommitIsNotReviewedYet() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .fixing,
        lastReviewedSHA: "old-sha"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let publishedSHA = LockIsolated<String?>("old-sha")
    let store = reviewLoopStore(
      session: session,
      commands: commands,
      headSHA: "local-sha",
      publishedSHA: publishedSHA
    )
    let turnEnded = BoardFeature.Action.reviewLoopAgentTurnEnded(
      worktreeID: session.worktreeID,
      tabID: session.primaryTerminalID,
      surfaceID: UUID(),
      agent: "claude",
      message: "Committed; pushing now."
    )

    await store.send(turnEnded)
    await store.receive(\._reviewLoopImplementationHeadResolved)
    #expect(store.state.sessions.first?.reviewLoop?.phase == .fixing)
    #expect(commands.value.isEmpty)

    publishedSHA.withValue { $0 = "pushed-sha" }
    await store.send(turnEnded)
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.expectedReviewSHA == "pushed-sha")
    #expect(loop.commitlessTurnCount == 0)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the pushed commit to be sent to the reviewer")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("expected pushed-sha"))
  }

  @Test(.dependencies) func continueOnAPausedRoundNeverResendsTheFindings() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        phase: .needsDecision,
        round: 1,
        lastReviewedSHA: "same-sha",
        lastReport: reviewReport(verdict: "blocked", sha: "same-sha", findings: ["Decide the boundary."]),
        pausedDuringFix: true
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "same-sha")

    await store.send(.continueReviewLoop(id: session.id, additionalRounds: 1))
    await store.receive(\._reviewLoopResumeHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    #expect(loop.maximumRounds == 5)
    guard case .sendPrompt(_, _, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected a nudge to the implementation terminal")
      return
    }
    #expect(prompt.contains("still open"))
    #expect(!prompt.contains("Decide the boundary."))
  }

  @Test(.dependencies) func blockedFindingsAskTheAgentForOptionsNotCode() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        phase: .needsDecision,
        lastReviewedSHA: "abc123",
        lastReport: reviewReport(verdict: "blocked", sha: "abc123", findings: ["Pick a recovery region."])
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(.continueReviewLoop(id: session.id, additionalRounds: 1))
    await store.finish()

    guard case .sendPrompt(_, _, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the blocked findings to reach the implementation terminal")
      return
    }
    #expect(prompt.contains("is blocked at abc123"))
    #expect(prompt.contains("wait for the answer"))
    #expect(prompt.contains("Pick a recovery region."))
  }

  @Test(.dependencies) func inspectingAPausedRoundOpensTheAgentTerminal() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(reviewerTerminalID: UUID(), phase: .needsDecision, pausedDuringFix: true)
    )
    let store = reviewLoopStore(session: session)

    await store.send(.openReviewLoopReviewer(id: session.id))

    #expect(store.state.activeTerminalBySession[session.id] == session.primaryTerminalID)
    #expect(store.state.sessions.first?.reviewLoop?.phase == .needsDecision)
  }

  @Test(.dependencies) func continueRoundNudgesTheAgentWhenNothingWasCommitted() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 2,
        maximumRounds: 5,
        lastReviewedSHA: "same-sha",
        escalationReason: "The implementation turn ended without a new commit after review round 2.",
        pausedDuringFix: true
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "same-sha")

    await store.send(.resumeReviewLoopRound(id: session.id))
    await store.receive(\._reviewLoopResumeHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    // The round stays open: no new round is spent and the limit is untouched.
    #expect(loop.round == 2)
    #expect(loop.maximumRounds == 5)
    #expect(!loop.pausedDuringFix)
    #expect(loop.escalationReason == nil)
    #expect(store.state.pendingReviewDecisions.isEmpty)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected a nudge to the implementation terminal")
      return
    }
    #expect(tabID.rawValue == session.primaryTerminalID)
    #expect(prompt.contains("Review round 2"))
    #expect(prompt.contains("still open"))
  }

  @Test(.dependencies) func continueRoundReviewsACommitThatLandedMeanwhile() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 2,
        maximumRounds: 5,
        lastReviewedSHA: "old-sha",
        pausedDuringFix: true
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "new-sha")

    await store.send(.resumeReviewLoopRound(id: session.id))
    await store.receive(\._reviewLoopResumeHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.round == 3)
    #expect(loop.expectedReviewSHA == "new-sha")
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the new commit to be sent to the reviewer")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("expected new-sha"))
  }

  @Test(.dependencies) func laterHidesADecisionUntilTheLoopAsksAgain() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        phase: .fixing,
        lastReviewedSHA: "same-sha"
      )
    )
    let store = reviewLoopStore(session: session, headSHA: "same-sha")

    await store.send(._reviewLoopImplementationHeadResolved(id: session.id, headSHA: nil))
    #expect(store.state.pendingReviewDecisions.map(\.id) == [session.id])

    await store.send(.snoozeReviewDecision(id: session.id))
    #expect(store.state.pendingReviewDecisions.isEmpty)
    #expect(store.state.sessions.first?.reviewLoop?.phase == .needsDecision)

    // Resume, then another unresolved head: a fresh escalation shows again.
    await store.send(.resumeReviewLoopRound(id: session.id))
    await store.receive(\._reviewLoopResumeHeadResolved)
    await store.send(._reviewLoopImplementationHeadResolved(id: session.id, headSHA: nil))
    #expect(store.state.pendingReviewDecisions.map(\.id) == [session.id])
  }

  @Test(.dependencies) func reviewLoopThatCannotStartBecomesATrayNotice() async throws {
    let session = reviewLoopSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
      $0.terminalClient.tabExists = { _, _ in false }
    }
    store.exhaustivity = .off

    await store.send(.startReviewLoop(id: session.id, repositories: [reviewLoopRepository()]))

    #expect(store.state.sessions.first?.reviewLoop == nil)
    #expect(store.state.pendingReviewDecisions.isEmpty)
    guard case .reviewLoopUnavailable(let sessionID, _, let message)? = store.state.trayCards.first?.kind
    else {
      Issue.record("Expected a reviewLoopUnavailable tray card")
      return
    }
    #expect(sessionID == session.id)
    #expect(message.contains("Resume the implementation terminal"))
  }

  @Test func reviewLoopStateDecodesOlderSnapshotsWithoutPausedDuringFix() throws {
    let json = #"{"phase":"needsDecision","round":2,"maximumRounds":5}"#
    let loop = try JSONDecoder().decode(ReviewLoopState.self, from: Data(json.utf8))
    #expect(loop.phase == .needsDecision)
    #expect(!loop.pausedDuringFix)
  }

  @Test(.dependencies) func askReviewerSendsTheAgentPushbackToTheReviewer() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .needsDecision,
        round: 2,
        maximumRounds: 5,
        lastReviewedSHA: "abc123",
        lastReport: reviewReport(
          verdict: "changes",
          sha: "abc123",
          findings: ["Guard against an empty response."]
        ),
        escalationReason: "The agent ended 3 turns in a row without pushing a new commit after review round 2.",
        pausedDuringFix: true,
        commitlessTurnCount: 3,
        lastAgentMessage: "The response can never be empty here: the upstream validator rejects it. "
          + "Is finding 1 still needed?"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)
    let loopBefore = try #require(session.reviewLoop)
    #expect(loopBefore.decisionChoices == [.resumeRound, .askReviewer])

    await store.send(.askReviewLoopReviewer(id: session.id))
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .conferring)
    #expect(loop.round == 2)
    #expect(!loop.pausedDuringFix)
    #expect(loop.commitlessTurnCount == 0)
    #expect(store.state.pendingReviewDecisions.isEmpty)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the agent's message to reach the reviewer terminal")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("upstream validator rejects it"))
    #expect(prompt.contains("pick the option you prefer"))
    #expect(prompt.contains("1. Guard against an empty response."))
    #expect(prompt.contains("SUPACOOL_REVIEW_RESULT_END"))
  }

  @Test(.dependencies) func askReviewerIsAvailableMidRoundWithoutParking() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .fixing,
        round: 1,
        lastReviewedSHA: "abc123",
        commitlessTurnCount: 1,
        lastAgentMessage: "Which of the two resolvers should own the dataset id?"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)
    #expect(session.reviewLoop?.canAskReviewer == true)

    await store.send(.askReviewLoopReviewer(id: session.id))
    await store.finish()

    #expect(store.state.sessions.first?.reviewLoop?.phase == .conferring)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the question to reach the reviewer terminal")
      return
    }
    #expect(tabID.rawValue == reviewerID)
    #expect(prompt.contains("Which of the two resolvers"))
  }

  @Test(.dependencies) func reviewerAnswerWithStandingFindingsGoesBackToTheAgentInTheSameRound() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .conferring,
        round: 2,
        maximumRounds: 5,
        lastReviewedSHA: "abc123",
        lastAgentMessage: "Is finding 1 still needed?"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(
          verdict: "changes",
          sha: "abc123",
          summary: "Finding 1 stands: the validator runs only on the write path.",
          findings: ["Guard the read path against an empty response."]
        )
      )
    )
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    #expect(loop.round == 2)
    #expect(loop.lastAgentMessage == nil)
    #expect(loop.lastSummary == "Finding 1 stands: the validator runs only on the write path.")
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the reviewer's answer to reach the implementation terminal")
      return
    }
    #expect(tabID.rawValue == session.primaryTerminalID)
    #expect(prompt.contains("Round 2 is still open"))
    #expect(prompt.contains("validator runs only on the write path"))
    #expect(prompt.contains("1. Guard the read path against an empty response."))
  }

  @Test(.dependencies) func reviewerWithdrawingEveryFindingPassesTheLoop() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .conferring,
        round: 2,
        lastReviewedSHA: "abc123"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(verdict: "pass", sha: "abc123", summary: "Agreed, the validator covers it.")
      )
    )

    #expect(store.state.sessions.first?.reviewLoop?.phase == .passed)
    #expect(commands.value.isEmpty)
  }

  @Test(.dependencies) func reviewerAnswerThatIsBlockedRoutesToChat() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        phase: .conferring,
        round: 2,
        lastReviewedSHA: "abc123"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(
          verdict: "blocked",
          sha: "abc123",
          summary: "We disagree on who owns the resolver; the user must decide.",
          findings: ["Pick one owner for dataset resolution."]
        )
      )
    )
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .fixing)
    #expect(!loop.pausedDuringFix)
    #expect(store.state.pendingReviewDecisions.isEmpty)
    guard case .sendPrompt(_, let tabID, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected blocked confer reply to route to the implementation chat")
      return
    }
    #expect(tabID.rawValue == session.primaryTerminalID)
    #expect(prompt.contains("wait for the answer"))
    #expect(prompt.contains("Pick one owner for dataset resolution."))
  }

  // The PR #328 incident: the loop sat on a session whose worktree was on
  // `morning-report` (upstream origin/main) while the agent pushed the PR from
  // another worktree. The round asked for main's tip, which is not in the PR.
  @Test(.dependencies) func aLoopWithAPullRequestReviewsThePullRequestHead() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        phase: .fixing,
        lastReviewedSHA: "old-pr-sha"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let headRequests = LockIsolated<[String]>([])
    let store = reviewLoopStore(
      session: session,
      commands: commands,
      headSHA: "main-tip-sha",
      publishedSHA: LockIsolated<String?>("main-tip-sha"),
      pullRequestHeads: [42: SupacoolPRHead(headRefName: "tra-511-fix", headRefOid: "new-pr-sha")],
      headRequests: headRequests
    )

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: UUID(),
        agent: "claude",
        message: "Pushed the fix."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    #expect(headRequests.value == ["acme/widgets#42"])
    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.expectedReviewSHA == "new-pr-sha")
    guard case .sendPrompt(_, _, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the PR head to be sent to the reviewer")
      return
    }
    #expect(prompt.contains("expected new-pr-sha"))
    #expect(!prompt.contains("main-tip-sha"))
  }

  @Test(.dependencies) func everyRoundStartReadsThePullRequestHead() async throws {
    let pullRequestURL = "https://github.com/acme/widgets/pull/42"
    let heads: [Int: SupacoolPRHead] = [42: SupacoolPRHead(headRefName: "feature", headRefOid: "pr-sha")]

    let rereview = reviewLoopStore(
      session: reviewLoopSession(
        loop: ReviewLoopState(
          reviewerTerminalID: UUID(),
          pullRequestURL: pullRequestURL,
          phase: .needsDecision,
          round: 2,
          lastReviewedSHA: "old-sha",
          lastReport: "Codex stopped without a handoff block."
        )
      ),
      headSHA: "main-tip-sha",
      pullRequestHeads: heads
    )
    await rereview.send(.continueReviewLoop(id: rereview.state.sessions[0].id, additionalRounds: 1))
    await rereview.receive(\._reviewLoopRereviewHeadResolved)
    await rereview.finish()
    #expect(rereview.state.sessions.first?.reviewLoop?.expectedReviewSHA == "pr-sha")

    let resume = reviewLoopStore(
      session: reviewLoopSession(
        loop: ReviewLoopState(
          reviewerTerminalID: UUID(),
          pullRequestURL: pullRequestURL,
          phase: .needsDecision,
          round: 2,
          lastReviewedSHA: "old-sha",
          pausedDuringFix: true
        )
      ),
      headSHA: "main-tip-sha",
      pullRequestHeads: heads
    )
    await resume.send(.resumeReviewLoopRound(id: resume.state.sessions[0].id))
    await resume.receive(\._reviewLoopResumeHeadResolved)
    await resume.finish()
    #expect(resume.state.sessions.first?.reviewLoop?.expectedReviewSHA == "pr-sha")
  }

  @Test(.dependencies) func anUnreachablePullRequestHeadParksInsteadOfUsingTheWorktree() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        phase: .fixing,
        lastReviewedSHA: "old-sha"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(
      session: session,
      commands: commands,
      headSHA: "main-tip-sha",
      publishedSHA: LockIsolated<String?>("main-tip-sha")
    )

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: UUID(),
        agent: "claude",
        message: "Pushed."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .needsDecision)
    #expect(loop.pausedDuringFix)
    #expect(loop.expectedReviewSHA == nil)
    #expect(loop.escalationReason?.contains("could not resolve its current commit") == true)
    #expect(commands.value.isEmpty)
  }

  @Test(.dependencies) func aLoopWithoutAPullRequestKeepsUsingTheWorktreeUpstream() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(reviewerTerminalID: UUID(), phase: .fixing, lastReviewedSHA: "old-sha")
    )
    let headRequests = LockIsolated<[String]>([])
    let store = reviewLoopStore(
      session: session,
      headSHA: "local-sha",
      publishedSHA: LockIsolated<String?>("pushed-sha"),
      headRequests: headRequests
    )

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: UUID(),
        agent: "claude",
        message: "Pushed."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    #expect(headRequests.value.isEmpty)
    #expect(store.state.sessions.first?.reviewLoop?.expectedReviewSHA == "pushed-sha")
  }

  // Several PRs are one piece of work: the round's revision is every head,
  // so a push to any PR is new, and one missing head leaves nothing to review.
  @Test func severalPullRequestsResolveToEveryHeadOrNone() async throws {
    let urls = ["https://github.com/acme/widgets/pull/42", "https://github.com/acme/widgets/pull/43"]
    func revision(_ heads: [Int: SupacoolPRHead]) async -> String? {
      let githubPR = SupacoolGithubPRClient(
        fetchMetadata: SupacoolGithubPRClient.testValue.fetchMetadata,
        fetchHead: { _, _, number in
          struct NoPullRequestHead: Error {}
          guard let head = heads[number] else { throw NoPullRequestHead() }
          return head
        }
      )
      return await BoardFeature.reviewHeadSHA(
        gitClient: GitClientDependency.liveValue,
        githubPR: githubPR,
        pullRequestURLs: urls,
        workspaceURL: URL(fileURLWithPath: "/tmp/repo")
      )
    }

    let both = await revision([
      42: SupacoolPRHead(headRefName: "part-1", headRefOid: "aaaaaaa1"),
      43: SupacoolPRHead(headRefName: "part-2", headRefOid: "bbbbbbb2"),
    ])
    let firstOnly = await revision([42: SupacoolPRHead(headRefName: "part-1", headRefOid: "aaaaaaa1")])
    let secondOnly = await revision([43: SupacoolPRHead(headRefName: "part-2", headRefOid: "bbbbbbb2")])

    #expect(both == "aaaaaaa1, bbbbbbb2")
    #expect(firstOnly == nil)
    #expect(secondOnly == nil)
  }

  @Test func revisionsCompareByTheirCommitSets() {
    #expect(BoardFeature.isSameRevision("aaaaaaa1, bbbbbbb2", "`aaaaaaa1` (PR #42), `bbbbbbb2` (PR #43)"))
    #expect(BoardFeature.isSameRevision("aaaaaaa1, bbbbbbb2", "bbbbbbb2 aaaaaaa1"))
    #expect(!BoardFeature.isSameRevision("aaaaaaa1, bbbbbbb2", "aaaaaaa1, ccccccc3"))
    #expect(!BoardFeature.isSameRevision("aaaaaaa1, bbbbbbb2", "aaaaaaa1"))
    #expect(BoardFeature.isSameRevision("old-sha", "old-sha"))
    #expect(!BoardFeature.isSameRevision("old-sha", nil))
  }

  @Test(.dependencies) func aPushToAnotherPullRequestOfTheLoopStartsARound() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        additionalPullRequestURLs: ["https://github.com/acme/widgets/pull/43"],
        phase: .fixing,
        lastReviewedSHA: "aaaaaaa1, bbbbbbb2"
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(
      session: session,
      commands: commands,
      pullRequestHeads: [
        42: SupacoolPRHead(headRefName: "part-1", headRefOid: "aaaaaaa1"),
        43: SupacoolPRHead(headRefName: "part-2", headRefOid: "ccccccc3"),
      ]
    )

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: session.primaryTerminalID,
        surfaceID: UUID(),
        agent: "claude",
        message: "Pushed the fix to part 2."
      )
    )
    await store.receive(\._reviewLoopImplementationHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .reviewing)
    #expect(loop.expectedReviewSHA == "aaaaaaa1, ccccccc3")
    guard case .sendPrompt(_, _, let prompt) = try #require(commands.value.first) else {
      Issue.record("Expected the new revision to reach the reviewer")
      return
    }
    #expect(prompt.contains("expected aaaaaaa1, ccccccc3"))
    #expect(prompt.contains("one per PR in the order listed"))
  }

  @Test(.dependencies) func aReviewOfEveryPullRequestHeadIsAccepted() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        additionalPullRequestURLs: ["https://github.com/acme/widgets/pull/43"],
        round: 2,
        expectedReviewSHA: "aaaaaaa1, bbbbbbb2",
        lastReviewedSHA: "aaaaaaa1, ccccccc3"
      )
    )
    let store = reviewLoopStore(session: session)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(verdict: "pass", sha: "`aaaaaaa1` (PR #42), `bbbbbbb2` (PR #43)")
      )
    )

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.escalationReason?.contains("stale findings") != true)
    #expect(loop.lastReviewedSHA == "aaaaaaa1, bbbbbbb2")
  }

  @Test(.dependencies) func aReviewOfOnlyOnePullRequestHeadIsStale() async throws {
    let reviewerID = UUID()
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        additionalPullRequestURLs: ["https://github.com/acme/widgets/pull/43"],
        round: 2,
        expectedReviewSHA: "aaaaaaa1, bbbbbbb2",
        lastReviewedSHA: "aaaaaaa1, ccccccc3"
      )
    )
    let store = reviewLoopStore(session: session)

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(verdict: "pass", sha: "bbbbbbb2")
      )
    )

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .needsDecision)
    #expect(loop.escalationReason?.contains("stale findings") == true)
  }

  @Test(.dependencies) func aRereviewWithoutAResolvedHeadParks() async throws {
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: UUID(),
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        phase: .needsDecision,
        round: 2,
        lastReviewedSHA: "old-sha",
        lastReport: "Codex stopped without a handoff block."
      )
    )
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = reviewLoopStore(session: session, commands: commands, headSHA: "main-tip-sha")

    await store.send(.continueReviewLoop(id: session.id, additionalRounds: 1))
    await store.receive(\._reviewLoopRereviewHeadResolved)
    await store.finish()

    let loop = try #require(store.state.sessions.first?.reviewLoop)
    #expect(loop.phase == .needsDecision)
    #expect(loop.round == 2)
    #expect(loop.expectedReviewSHA == nil)
    #expect(loop.escalationReason?.contains("could not resolve the current commit") == true)
    #expect(commands.value.isEmpty)
  }

  // The verdict lands on the PR as a review pinned to the reviewed commit; when
  // GitHub refuses APPROVE (own PR), the record falls back to a COMMENT.
  @Test(.dependencies) func reviewerVerdictIsPostedToThePullRequest() async throws {
    let reviewerID = UUID()
    let sha = String(repeating: "a", count: 40)
    let session = reviewLoopSession(
      loop: ReviewLoopState(
        reviewerTerminalID: reviewerID,
        pullRequestURL: "https://github.com/acme/widgets/pull/42",
        expectedReviewSHA: sha
      )
    )
    let posts = LockIsolated<[String]>([])
    let store = reviewLoopStore(session: session)
    store.dependencies.supacoolGithubPR.postReview = { owner, repo, number, commitID, event, body in
      posts.withValue { $0.append("\(owner)/\(repo)#\(number) \(commitID) \(event) \(body.contains("Looks good."))") }
      struct OwnPullRequest: Error {}
      if event == "APPROVE" { throw OwnPullRequest() }
    }

    await store.send(
      .reviewLoopAgentTurnEnded(
        worktreeID: session.worktreeID,
        tabID: reviewerID,
        surfaceID: reviewerID,
        agent: "codex",
        message: reviewReport(verdict: "pass", sha: sha, summary: "Looks good.")
      )
    )
    await store.finish()

    #expect(store.state.sessions.first?.reviewLoop?.phase == .passed)
    #expect(posts.value == ["acme/widgets#42 \(sha) APPROVE true", "acme/widgets#42 \(sha) COMMENT true"])
  }

  @Test func pullRequestHeadDecodesFromGhJSON() throws {
    let head = try decodeHead(stdout: #"{"headRefName":"tra-511-fix","headRefOid":"783202409abc"}"#)
    #expect(head == SupacoolPRHead(headRefName: "tra-511-fix", headRefOid: "783202409abc"))
    #expect(throws: (any Error).self) { try decodeHead(stdout: #"{"headRefName":"x"}"#) }
  }

}

@MainActor
private func reviewLoopStore(
  session: AgentSession,
  commands: LockIsolated<[TerminalClient.Command]> = LockIsolated<[TerminalClient.Command]>([]),
  headSHA: String? = nil,
  publishedSHA: LockIsolated<String?> = LockIsolated<String?>(nil),
  pullRequestHeads: [Int: SupacoolPRHead] = [:],
  headRequests: LockIsolated<[String]> = LockIsolated<[String]>([])
) -> TestStoreOf<BoardFeature> {
  let state = BoardFeature.State()
  state.$sessions.withLock { $0 = [session] }
  let store = TestStore(initialState: state) {
    BoardFeature()
  } withDependencies: {
    $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
    $0.terminalClient.tabExists = { _, _ in true }
    $0.terminalClient.send = { command in
      commands.withValue { $0.append(command) }
    }
    $0[GitClientDependency.self].publishedHeadSHA = { _ in publishedSHA.value }
    $0[GitClientDependency.self].branchName = { _ in nil }
    $0.supacoolGithubPR.fetchHead = { owner, repo, number in
      headRequests.withValue { $0.append("\(owner)/\(repo)#\(number)") }
      struct NoPullRequestHead: Error {}
      guard let head = pullRequestHeads[number] else { throw NoPullRequestHead() }
      return head
    }
    $0[GitClientDependency.self].commitHistory = { _, _ in
      guard let headSHA else { return [] }
      return [
        GitCommitHistoryEntry(
          hash: headSHA,
          shortHash: String(headSHA.prefix(7)),
          date: Date(timeIntervalSince1970: 1_750_000_000),
          author: "Tester",
          subject: "Head"
        ),
      ]
    }
  }
  store.exhaustivity = .off
  return store
}

private func reviewLoopSession(id: UUID = UUID(), loop: ReviewLoopState? = nil) -> AgentSession {
  AgentSession(
    id: id,
    repositoryID: "/tmp/repo",
    worktreeID: "/tmp/repo",
    agent: .claude,
    initialPrompt: "Fix the ticket",
    displayName: "Fix the ticket",
    reviewLoop: loop,
    references: [
      .pullRequest(owner: "acme", repo: "widgets", number: 42, state: .open, title: "Fix")
    ]
  )
}

private func reviewLoopRepository() -> Repository {
  Repository(
    id: "/tmp/repo",
    rootURL: URL(fileURLWithPath: "/tmp/repo"),
    name: "repo",
    worktrees: []
  )
}

private func reviewReport(
  verdict: String,
  sha: String,
  summary: String = "Review complete.",
  findings: [String] = []
) -> String {
  let encodedFindings = findings.map { "\"\($0)\"" }.joined(separator: ",")
  return """
    SUPACOOL_REVIEW_RESULT
    {"verdict":"\(verdict)","reviewed_sha":"\(sha)","summary":"\(summary)","findings":[\(encodedFindings)]}
    """
}
