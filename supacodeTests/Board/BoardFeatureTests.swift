import AppKit
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Testing

@testable import Supacool

@MainActor
// `@Shared(.trashedSessions)` is process-global; the trash + removeSession
// tests both mutate it and would race when Swift Testing parallelizes them.
// Serialize the whole suite — precedent: `AppFeatureDeeplinkTests`.
@Suite(.serialized)
struct BoardFeatureTests {
  // MARK: - Session CRUD

  @Test(.dependencies) func createSessionAddsToListAndFocuses() async {
    struct NoInference: Error {}
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    } withDependencies: {
      // createSession kicks off a background LLM call to refine the
      // display name; stub it out here so the effect terminates without
      // dispatching a follow-up action that would fail the exhaustivity
      // check.
      $0.backgroundInferenceClient.infer = { _, _ in throw NoInference() }
    }
    let session = Self.sampleSession()

    // createSession intentionally does NOT focus the new card — the user
    // stays on the board and sees it appear in "In Progress."
    await store.send(.createSession(session)) {
      $0.$sessions.withLock { $0 = [session] }
      $0.trayCards = [Self.sessionCreatingCard(for: session)]
    }
  }

  @Test(.dependencies) func createSessionRefinesDisplayNameViaInference() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    } withDependencies: {
      $0.backgroundInferenceClient.infer = { _, _ in "Fix Failing Unit Tests" }
    }
    let session = Self.sampleSession()  // prompt: "Fix the failing tests" → derived "Fix the failing tests"
    let sessionID = session.id

    await store.send(.createSession(session)) {
      $0.$sessions.withLock { $0 = [session] }
      $0.trayCards = [Self.sessionCreatingCard(for: session)]
    }
    await store.receive(\._autoDisplayNameSuggested) {
      $0.$sessions.withLock { sessions in
        sessions[0].displayName = "Fix Failing Unit Tests"
      }
    }
    _ = sessionID
  }

  @Test(.dependencies) func createSessionKeepsPinnedDisplayNameDespiteInference() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    } withDependencies: {
      $0.backgroundInferenceClient.infer = { _, _ in "LLM Generated Name" }
    }
    // Pin a custom displayName up front (simulates the PR-URL flow
    // setting "PR #42: Fix the widget"). The inference result must NOT
    // clobber it.
    let session = Self.sampleSession(displayName: "PR #42: Fix the widget")
    await store.send(.createSession(session)) {
      $0.$sessions.withLock { $0 = [session] }
      $0.trayCards = [Self.sessionCreatingCard(for: session)]
    }
    // No _autoDisplayNameSuggested is expected — the effect short-circuits
    // before calling infer because displayName != deriveDisplayName(prompt).
  }

  // MARK: - sanitizeSessionTitle

  @Test func sanitizeSessionTitleAcceptsWellFormedTitles() {
    #expect(sanitizeSessionTitle("Fix Failing Unit Tests") == "Fix Failing Unit Tests")
    #expect(sanitizeSessionTitle("Fix Board Clipping.") == "Fix Board Clipping")
    #expect(sanitizeSessionTitle("\"Fix Board Clipping\"") == "Fix Board Clipping")
    #expect(sanitizeSessionTitle("**Fix `BoardView` Clipping**") == "Fix BoardView Clipping")
    #expect(sanitizeSessionTitle("## Fix Board Clipping") == "Fix Board Clipping")
    #expect(sanitizeSessionTitle("\n\nFix Board Clipping\nExtra explanation line") == "Fix Board Clipping")
  }

  @Test func sanitizeSessionTitleRejectsAnswersThatIgnoredTheBrief() {
    // Regression: claudeCLI-mode inference once returned a full agent
    // report instead of a title; first-line + prefix(60) turned it into
    // the card title "The fix is built and ready. One honesty note: a
    // fresh **isol". Essay-shaped answers must be rejected outright so
    // the deterministic prompt-derived name survives.
    let essay = """
      The fix is built and ready. One honesty note: a fresh **isolated \
      preview starts with an empty board**, so it can't reproduce the overflow.
      """
    #expect(sanitizeSessionTitle(essay) == "")
    #expect(sanitizeSessionTitle("One Two Three Four Five Six Seven Eight Nine") == "")
    #expect(sanitizeSessionTitle("") == "")
    #expect(sanitizeSessionTitle("\"\"") == "")
  }

  // MARK: - Linear inbox

  @Test(.dependencies) func linearInboxOpenSessionClosesTheInboxAndFocuses() async {
    let session = Self.sampleSession()
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.linearInbox = LinearInboxFeature.State(availableRepositories: [])

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.linearInbox(.presented(.delegate(.openSession(sessionID: session.id)))))
    await store.receive(\.focusSession)
    #expect(store.state.linearInbox == nil)
    #expect(store.state.focusedSessionID == session.id)
  }

  @Test(.dependencies) func linearInboxOpenSessionIgnoresDeadSessions() async {
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [] }
    state.linearInbox = LinearInboxFeature.State(availableRepositories: [])

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.linearInbox(.presented(.delegate(.openSession(sessionID: UUID())))))
    // Inbox stays open, nothing gets focused.
    #expect(store.state.linearInbox != nil)
    #expect(store.state.focusedSessionID == nil)
  }

  // MARK: - References

  /// PR refresh used to be triggered directly by `.cardAppeared`. That
  /// dispatch path was removed when we moved to a single global
  /// `_runPRRefreshTick` scheduler (architectural fix for the
  /// per-session × per-cardAppeared spawn storm), so this test now
  /// exercises the tick path instead.
  ///
  /// Uses a `TestClock` for `\.continuousClock` so the timeout-arm
  /// `clock.sleep(...)` inside `fetchPRWithTimeout` parks forever and
  /// the mocked `viewPullRequest` (which returns synchronously) is
  /// guaranteed to win the TaskGroup race.
  @Test(.dependencies) func prRefreshTickResolvesUnresolvedPullRequests() async {
    let ref = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 42, state: nil, title: nil
    )
    var session = Self.sampleSession()
    session.references = [ref]
    session.referencesScannedAt = Date()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let lookups = LockIsolated<[String]>([])
    let testClock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = testClock
      $0.date = .constant(Date())
      $0.githubCLI.viewPullRequest = { owner, repo, number in
        lookups.withValue { $0.append("\(owner)/\(repo)#\(number)") }
        return PullRequestSnapshot(state: .open, title: "Add widgets")
      }
    }
    store.exhaustivity = .off

    await store.send(._runPRRefreshTick)
    await store.skipReceivedActions()
    await store.finish()

    #expect(lookups.value.count == 1)
    #expect(lookups.value.first == "acme/widgets#42")
    #expect(
      store.state.sessions.first?.references == [
        .pullRequest(owner: "acme", repo: "widgets", number: 42, state: .open, title: "Add widgets")
      ]
    )
  }

  @Test(.dependencies) func removeReferenceUnlinksAndRecordsDismissal() async {
    let kept = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 1, state: .merged, title: nil
    )
    let unlinked = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 2, state: .open, title: nil
    )
    var session = Self.sampleSession()
    session.references = [kept, unlinked]
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.removeReference(id: session.id, dedupeKey: unlinked.dedupeKey)) {
      $0.$sessions.withLock { sessions in
        sessions[0].references = [kept]
        sessions[0].dismissedReferenceKeys = [unlinked.dedupeKey]
      }
    }
  }

  /// An agent that mistypes a PR URL (`centramai/…` for `centrumai/…`) left a
  /// twin row stuck on "Loading…" forever, because `gh pr view` on a repo
  /// that does not exist can never succeed. A not-found answer drops the
  /// never-resolved twin and dismisses it so a rescan can't re-add it.
  @Test(.dependencies) func prReferenceNotFoundDropsUnresolvedTwinOnly() async {
    let real = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 5723, state: .open, title: "Real"
    )
    let typo = SessionReference.pullRequest(
      owner: "acmee", repo: "widgets", number: 5723, state: nil, title: nil
    )
    var withTypo = Self.sampleSession()
    withTypo.references = [real, typo]
    // Same key, but it resolved once — a later not-found means lost access,
    // not a typo, so this session keeps its chip.
    let resolvedTypo = SessionReference.pullRequest(
      owner: "acmee", repo: "widgets", number: 5723, state: .merged, title: "Old"
    )
    var withResolved = Self.sampleSession()
    withResolved.references = [resolvedTypo]
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [withTypo, withResolved] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_000))
    }
    // The failure cooldown jitter is random; only the session edits matter.
    store.exhaustivity = .off

    await store.send(._prReferenceNotFound(refKey: typo.dedupeKey)) {
      $0.$sessions.withLock { sessions in
        sessions[0].references = [real]
        sessions[0].dismissedReferenceKeys = [typo.dedupeKey]
      }
    }
    #expect(store.state.sessions[1].references == [resolvedTypo])
    #expect(store.state.sessions[1].dismissedReferenceKeys.isEmpty)
    #expect(store.state.prRefreshFailureAt[typo.dedupeKey] != nil)
  }

  @Test func pullRequestNotFoundClassifiesOnlyMissingRepoOrNumber() {
    let missingRepo = GithubCLIError.commandFailed(
      "stderr:\nGraphQL: Could not resolve to a Repository with the name 'o/r'. (repository)"
    )
    let missingNumber = GithubCLIError.commandFailed(
      "stderr:\nGraphQL: Could not resolve to a PullRequest with the number of 9. (repository.pullRequest)"
    )
    let rateLimited = GithubCLIError.commandFailed("stderr:\nGraphQL: API rate limit exceeded")
    #expect(BoardFeature.isPullRequestNotFound(missingRepo))
    #expect(BoardFeature.isPullRequestNotFound(missingNumber))
    #expect(!BoardFeature.isPullRequestNotFound(rateLimited))
    #expect(!BoardFeature.isPullRequestNotFound(PRRefreshTimeoutError()))
  }

  @Test(.dependencies) func addReferencesParsesRawTextAndClearsDismissal() async {
    let existing = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 1, state: .open, title: nil
    )
    // The user previously unlinked this PR; a manual re-add must override that.
    let relinked = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 2, state: nil, title: nil
    )
    var session = Self.sampleSession()
    session.references = [existing]
    session.dismissedReferenceKeys = [relinked.dedupeKey]
    session.referencesScannedAt = Date()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date())
      $0.continuousClock = TestClock()
      // Use the real regex parser so the test exercises the same extraction
      // the scanner uses in production.
      $0.sessionReferenceScannerClient.scanText = { text, prefixes in
        SessionReferenceScannerLive.scanText(text, allowedPrefixes: prefixes)
      }
      // The add triggers a follow-up `refreshPRReferences`; give it a stub so
      // the newly-linked PR resolves deterministically instead of shelling out.
      $0.githubCLI.viewPullRequest = { _, _, _ in
        PullRequestSnapshot(state: .open, title: "Add widgets")
      }
    }
    // The follow-up refresh mutates PR state asynchronously; assert on the
    // reference identity (dedupe keys) and dismissal rather than exhaustively.
    store.exhaustivity = .off

    await store.send(
      .addReferences(id: session.id, rawText: "https://github.com/acme/widgets/pull/2")
    )
    await store.skipReceivedActions()
    await store.finish()

    let refs = store.state.sessions.first?.references ?? []
    #expect(refs.map(\.dedupeKey) == [existing.dedupeKey, relinked.dedupeKey])
    #expect(store.state.sessions.first?.dismissedReferenceKeys.contains(relinked.dedupeKey) == false)
  }

  @Test(.dependencies) func addReferencesIgnoresTextWithNoMatch() async {
    var session = Self.sampleSession()
    session.references = []
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.sessionReferenceScannerClient.scanText = { text, prefixes in
        SessionReferenceScannerLive.scanText(text, allowedPrefixes: prefixes)
      }
    }

    // Nothing parseable → no state change and no follow-up effect.
    await store.send(.addReferences(id: session.id, rawText: "just some prose"))
    await store.finish()

    #expect(store.state.sessions.first?.references.isEmpty == true)
  }

  @Test(.dependencies) func referencesScanRecordsOwnershipEvidence() async {
    let created = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 1, state: nil, title: nil
    )
    let mentioned = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 2, state: nil, title: nil
    )
    let now = Date(timeIntervalSince1970: 5_000_000)
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
    }
    store.exhaustivity = .off

    await store.send(
      ._referencesScanned(
        id: session.id,
        refs: [created, mentioned],
        // A key the session doesn't hold must not be recorded as created.
        createdPullRequestKeys: [created.dedupeKey, "pr:acme/widgets#99"]
      )
    )

    let marks = store.state.sessions.first?.pullRequestOwnership
    #expect(marks?.created == [created.dedupeKey])
    #expect(marks?.firstSeenAt == [created.dedupeKey: now, mentioned.dedupeKey: now])
  }

  @Test(.dependencies) func strayPullRequestOnSecondSessionWarns() async {
    let pr = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 7, state: .open, title: nil
    )
    var owner = Self.sampleSession(displayName: "Owner")
    owner.references = [pr]
    owner.pullRequestOwnership.created = [pr.dedupeKey]
    let stray = Self.sampleSession(displayName: "Stray")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [owner, stray] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 5_000_000))
    }
    store.exhaustivity = .off

    await store.send(._referencesScanned(id: stray.id, refs: [pr]))
    await store.receive(\.delegate.pullRequestPickedUpByWatcher)

    // The owner picking the PR up again on a rescan is not news.
    await store.send(._referencesScanned(id: owner.id, refs: [pr]))
    await store.finish()
  }

  @Test(.dependencies) func claimingAPullRequestMovesOwnershipAndQuietsTheOldOwner() async throws {
    let pr = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 7, state: .open, title: nil
    )
    var first = Self.sampleSession(displayName: "First")
    first.references = [pr]
    first.pullRequestOwnership.created = [pr.dedupeKey]
    var second = Self.sampleSession(displayName: "Second")
    second.references = [pr]
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [first, second] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 5_000_000))
    }
    store.exhaustivity = .off
    #expect(PullRequestOwnership.ownerID(of: pr.dedupeKey, in: store.state.sessions) == first.id)

    await store.send(.claimPullRequest(id: second.id, dedupeKey: pr.dedupeKey))

    let sessions = store.state.sessions
    #expect(PullRequestOwnership.ownerID(of: pr.dedupeKey, in: sessions) == second.id)
    let firstNow = try #require(sessions.first { $0.id == first.id })
    #expect(PullRequestOwnership.roles(for: firstNow, in: sessions)[pr.dedupeKey]?.needsAttention == false)
  }

  @Test(.dependencies) func acknowledgingAWatchedPullRequestSilencesIt() async throws {
    let pr = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 7, state: .open, title: nil
    )
    var owner = Self.sampleSession(displayName: "Owner")
    owner.references = [pr]
    owner.pullRequestOwnership.created = [pr.dedupeKey]
    var watcher = Self.sampleSession(displayName: "Watcher")
    watcher.references = [pr]
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [owner, watcher] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.acknowledgePullRequestWatching(id: watcher.id, dedupeKey: pr.dedupeKey))

    let sessions = store.state.sessions
    let watcherNow = try #require(sessions.first { $0.id == watcher.id })
    let role = PullRequestOwnership.roles(for: watcherNow, in: sessions)[pr.dedupeKey]
    #expect(role?.isWatcher == true)
    #expect(role?.needsAttention == false)
  }

  @Test(.dependencies) func dismissedReferenceDoesNotReturnOnRescan() async {
    let kept = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 1, state: .open, title: nil
    )
    let dismissed = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 2, state: .merged, title: nil
    )
    var session = Self.sampleSession()
    session.references = [kept]
    session.dismissedReferenceKeys = [dismissed.dedupeKey]
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date())
    }
    // `_referencesScanned` stamps `referencesScannedAt` off the real clock,
    // so assert the references outcome directly rather than exhaustively.
    store.exhaustivity = .off

    // A rescan re-discovers the dismissed PR in the transcript; it must
    // be filtered back out rather than re-surfaced.
    await store.send(._referencesScanned(id: session.id, refs: [kept, dismissed]))
    await store.finish()

    #expect(store.state.sessions.first?.references == [kept])
  }

  @Test(.dependencies) func prRefreshTickUpdatesCachedOpenPullRequests() async {
    let ref = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 42, state: .open, title: "Add widgets"
    )
    var session = Self.sampleSession()
    session.references = [ref]
    session.referencesScannedAt = Date()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let lookups = LockIsolated<[String]>([])
    let testClock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = testClock
      $0.date = .constant(Date())
      $0.githubCLI.viewPullRequest = { owner, repo, number in
        lookups.withValue { $0.append("\(owner)/\(repo)#\(number)") }
        return PullRequestSnapshot(state: .closed, title: "Add widgets")
      }
    }
    store.exhaustivity = .off

    await store.send(._runPRRefreshTick)
    await store.skipReceivedActions()
    await store.finish()

    #expect(lookups.value == ["acme/widgets#42"])
    #expect(store.state.sessions.first?.references == [
      .pullRequest(owner: "acme", repo: "widgets", number: 42, state: .closed, title: "Add widgets")
    ])
  }

  @Test(.dependencies) func prRefreshTickSkipsRecentlyRefreshedPullRequests() async {
    let now = Date(timeIntervalSince1970: 1_000)
    let ref = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 42, state: .open, title: "Add widgets"
    )
    var session = Self.sampleSession()
    session.references = [ref]
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.prRefreshSuccessAt[ref.dedupeKey] = now
    let lookups = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now.addingTimeInterval(10))
      $0.githubCLI.viewPullRequest = { owner, repo, number in
        lookups.withValue { $0.append("\(owner)/\(repo)#\(number)") }
        return PullRequestSnapshot(state: .closed, title: "Add widgets")
      }
    }

    await store.send(._runPRRefreshTick)

    #expect(lookups.value.isEmpty)
  }

  /// `.cardAppeared` still drives the transcript scan + ref merge; only
  /// the PR fetch moved to the global tick. So a cardAppeared on a
  /// session with no prior scan should pick up scanner-supplied refs
  /// and merge them in; PR state stays `nil` because no tick has run.
  @Test(.dependencies) func cardAppearedMergesPromptAndTerminalTranscriptReferences() async {
    var session = Self.sampleSession()
    session.references = []
    session.referencesScannedAt = nil
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date())
      $0.sessionReferenceScannerClient.scanText = { _, _ in [.ticket(id: "CEN-10")] }
      $0.sessionReferenceScannerClient.scanTerminalTranscript = { _, _ in [
        .pullRequest(owner: "acme", repo: "widgets", number: 42, state: nil, title: nil),
      ] }
    }
    store.exhaustivity = .off

    await store.send(.cardAppeared(id: session.id))
    await store.skipReceivedActions()

    #expect(store.state.sessions.first?.references == [
      .ticket(id: "CEN-10"),
      .pullRequest(owner: "acme", repo: "widgets", number: 42, state: nil, title: nil),
    ])
  }

  /// Once the tick runs after the scan, the PR fanout should populate
  /// state on the same session (and any other session referencing it).
  /// This is the dedupe-across-sessions invariant the global scheduler
  /// was introduced for.
  @Test(.dependencies) func prRefreshTickFansOutAcrossSessionsReferencingTheSamePR() async {
    let ref = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 42, state: nil, title: nil
    )
    var session1 = Self.sampleSession()
    session1.references = [ref]
    session1.referencesScannedAt = Date()
    var session2 = Self.sampleSession(id: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!)
    session2.references = [ref]
    session2.referencesScannedAt = Date()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session1, session2] }
    let lookups = LockIsolated<[String]>([])
    let testClock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = testClock
      $0.date = .constant(Date())
      $0.githubCLI.viewPullRequest = { owner, repo, number in
        lookups.withValue { $0.append("\(owner)/\(repo)#\(number)") }
        return PullRequestSnapshot(state: .merged, title: "Add widgets")
      }
    }
    store.exhaustivity = .off

    await store.send(._runPRRefreshTick)
    await store.skipReceivedActions()
    await store.finish()

    // Only ONE network round-trip even though TWO sessions reference
    // the PR.
    #expect(lookups.value.count == 1)
    // Both sessions get the new state.
    for session in store.state.sessions {
      #expect(session.references == [
        .pullRequest(owner: "acme", repo: "widgets", number: 42, state: .merged, title: "Add widgets")
      ])
    }
  }

  /// Regression: a popover-driven `.refreshPRReferences` that fires while a
  /// scheduler `_runPRRefreshTick` fetch is still in-flight used to strand the
  /// in-flight PR key forever, freezing its card (a merged PR stuck rendering
  /// OPEN/green). Both call sites share `PRRefresherTickCancelID`; with
  /// `cancelInFlight: true` the popover refresh tore down the live tick batch,
  /// and TCA's `Send` no-ops once `Task.isCancelled`, so the terminal
  /// `_prStateFanout` that removes the key from `prRefreshInFlight` was
  /// swallowed. After the fix (`cancelInFlight: false`) batches always drain,
  /// so the key clears and the fresh `.merged` state lands.
  ///
  /// `#3613` is the open PR whose tick fetch we gate mid-flight; `#3622` is a
  /// closed ref the popover refresh (visible mode includes CLOSED) picks up,
  /// giving the second `prRefreshEffect` a non-empty batch so it actually
  /// dispatches and — under the old code — cancels the tick.
  @Test(.dependencies) func popoverRefreshDuringInFlightTickDoesNotStrandPRState() async {
    // Both carry titles: a nil title would pull the closed ref into the
    // automatic tick (title backfill), emptying the popover refresh's batch
    // and silently de-fanging this regression scenario.
    let gated = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 3613, state: .open, title: "Gated"
    )
    let closed = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 3622, state: .closed, title: "Closed"
    )
    var session = Self.sampleSession()
    session.references = [gated, closed]
    session.referencesScannedAt = Date()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    // Gate the #3613 fetch so it is genuinely in-flight when the popover
    // refresh arrives. No clocks/sleeps: `started` fires the instant the
    // fetch is entered, `release` lets it complete on the test's command.
    let started = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    let testClock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = testClock
      $0.date = .constant(Date())
      $0.githubCLI.viewPullRequest = { _, _, number in
        if number == 3613 {
          started.continuation.yield(())
          var iterator = release.stream.makeAsyncIterator()
          _ = await iterator.next()
          return PullRequestSnapshot(state: .merged, title: "Gated")
        }
        return PullRequestSnapshot(state: .closed, title: "Closed")
      }
    }
    store.exhaustivity = .off

    // Kick the scheduler tick; the #3613 fetch parks on the gate.
    await store.send(._runPRRefreshTick)
    var startedIterator = started.stream.makeAsyncIterator()
    _ = await startedIterator.next()

    // Open the PR popover while #3613 is still fetching — shares the cancel ID.
    await store.send(.refreshPRReferences(id: session.id))

    // Let the parked fetch finish and drain everything.
    release.continuation.yield(())
    release.continuation.finish()
    started.continuation.finish()
    await store.skipReceivedActions()
    await store.finish()

    // The in-flight bookkeeping must fully drain — no stranded keys.
    #expect(store.state.prRefreshInFlight.isEmpty)
    // And the gated PR must have picked up its fresh merged state.
    #expect(
      store.state.sessions.first?.references.contains(
        .pullRequest(owner: "acme", repo: "widgets", number: 3613, state: .merged, title: "Gated")
      ) == true
    )
  }

  /// The popover's refresh button must fetch even inside the success cache
  /// window — that's exactly when the user just merged on GitHub.
  @Test(.dependencies) func forcedPRRefreshBypassesSuccessCache() async {
    let ref = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 7, state: .open, title: "Ship it"
    )
    var session = Self.sampleSession()
    session.references = [ref]
    session.referencesScannedAt = Date()
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let now = Date()
    state.prRefreshSuccessAt[ref.dedupeKey] = now

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date = .constant(now)
      $0.githubCLI.viewPullRequest = { _, _, _ in PullRequestSnapshot(state: .merged, title: "Ship it") }
    }
    store.exhaustivity = .off

    // Cached: the throttled popover-open refresh does nothing.
    await store.send(.refreshPRReferences(id: session.id))
    await store.finish()
    #expect(store.state.sessions.first?.references == [ref])

    await store.send(.refreshPRReferences(id: session.id, force: true))
    await store.skipReceivedActions()
    await store.finish()
    #expect(
      store.state.sessions.first?.references
        == [.pullRequest(owner: "acme", repo: "widgets", number: 7, state: .merged, title: "Ship it")]
    )
  }

  /// When a PR fanout flips a session's PR from their court (CI running) to
  /// the user's (CI failed), the reducer emits a one-shot
  /// `pullRequestReturnedToCourt` delegate so AppFeature can notify.
  @Test(.dependencies) func prFanoutBackToCourtEmitsNotificationDelegate() async {
    let ref = SessionReference.pullRequest(
      owner: "acme", repo: "widgets", number: 42, state: .open, title: "Fix it"
    )
    var session = Self.sampleSession(displayName: "Proper Waiting")
    session.references = [ref]
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    // Prior snapshot: CI still running → their court.
    state.prReferenceSnapshots[ref.dedupeKey] = PullRequestSnapshot(
      state: .open,
      title: "Fix it",
      statusChecks: [GithubPullRequestStatusCheck(name: "CI", status: "IN_PROGRESS")]
    )

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date())
    }
    store.exhaustivity = .off

    // CI just failed → ball is back in the user's court.
    let failed = PullRequestSnapshot(
      state: .open,
      title: "Fix it",
      statusChecks: [GithubPullRequestStatusCheck(name: "CI", status: "COMPLETED", conclusion: "FAILURE")]
    )
    await store.send(._prStateFanout(refKey: ref.dedupeKey, snapshot: failed))
    await store.receive(\.delegate.pullRequestReturnedToCourt)
  }

  @Test(.dependencies) func renameSessionUpdatesDisplayName() async {
    let session = Self.sampleSession(displayName: "Old Name")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.renameSession(id: session.id, newName: "  New Name  ")) {
      $0.$sessions.withLock { sessions in
        sessions[0].displayName = "New Name"
      }
    }
  }

  @Test(.dependencies) func renameSessionIgnoresEmptyName() async {
    let session = Self.sampleSession(displayName: "Keep Me")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    // Whitespace-only rename should be a no-op.
    await store.send(.renameSession(id: session.id, newName: "   "))
  }

  @Test(.dependencies) func togglePriorityFlipsPersistedBit() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.togglePriority(id: session.id)) {
      $0.$sessions.withLock { $0[0].isPriority = true }
    }

    await store.send(.togglePriority(id: session.id)) {
      $0.$sessions.withLock { $0[0].isPriority = false }
    }
  }

  @Test(.dependencies) func parkSessionMarksParkedDestroysTabAndReleasesOwnedProcesses() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_111)
    let transition = Date(timeIntervalSince1970: 1_750_000_000)
    var session = Self.sampleSession()
    session.updatePrimaryTerminal {
      $0.lastKnownBusy = true
      $0.lastBusyTransitionAt = transition
    }
    let repo = Repository(
      id: session.repositoryID,
      rootURL: URL(fileURLWithPath: session.repositoryID),
      name: "Repo",
      worktrees: []
    )
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.focusedSessionID = session.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }

    await store.send(.parkSession(id: session.id, repositories: [repo])) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = true
        sessions[0].updatePrimaryTerminal {
          $0.lastKnownBusy = false
          $0.lastBusyTransitionAt = nil
          $0.lastActivityAt = now
        }
      }
      $0.focusedSessionID = nil
    }
    await store.finish()

    let commands = sentCommands.value
    #expect(commands.count == 2)
    let destroyCommand = try #require(commands.first)
    guard case .destroyTab(let worktree, let tabID) = destroyCommand else {
      Issue.record("Expected destroyTab command, got \(destroyCommand)")
      return
    }
    #expect(tabID.rawValue == session.id)
    #expect(worktree.id == session.worktreeID)
    #expect(
      commands.dropFirst().first == .releaseOwnedProcesses(worktreePath: session.currentWorkspacePath)
    )
  }

  @Test(.dependencies) func parkSessionKeepsOwnedProcessesWhenSiblingStillUnparked() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_111)
    let session = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
      worktreeID: "/tmp/repo/wt"
    )
    let sibling = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
      worktreeID: session.worktreeID
    )
    let repo = Repository(
      id: session.repositoryID,
      rootURL: URL(fileURLWithPath: session.repositoryID),
      name: "Repo",
      worktrees: []
    )
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session, sibling] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }

    await store.send(.parkSession(id: session.id, repositories: [repo])) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = true
        sessions[0].updatePrimaryTerminal {
          $0.lastKnownBusy = false
          $0.lastBusyTransitionAt = nil
          $0.lastActivityAt = now
        }
      }
    }
    await store.finish()

    let commands = sentCommands.value
    #expect(commands.count == 1)
    guard case .destroyTab = try #require(commands.first) else {
      Issue.record("Expected only destroyTab command, got \(commands)")
      return
    }
  }

  @Test(.dependencies)
  func parkActiveSessionMarksParkedAndReleasesOwnedProcessesWithoutDestroyingTab() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_222)
    let transition = Date(timeIntervalSince1970: 1_750_000_000)
    var session = Self.sampleSession()
    session.updatePrimaryTerminal {
      $0.lastKnownBusy = true
      $0.lastBusyTransitionAt = transition
    }
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.focusedSessionID = session.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }

    await store.send(.parkActiveSession(id: session.id)) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = true
        sessions[0].parkedActive = true
        sessions[0].updatePrimaryTerminal { $0.lastActivityAt = now }
      }
      $0.focusedSessionID = nil
    }

    await store.finish()

    #expect(store.state.sessions[0].lastKnownBusy)
    #expect(store.state.sessions[0].lastBusyTransitionAt == transition)
    #expect(
      sentCommands.value == [.releaseOwnedProcesses(worktreePath: session.currentWorkspacePath)]
    )
  }

  @Test(.dependencies) func unparkSessionClearsParkedAndStandbyBits() async {
    let now = Date(timeIntervalSince1970: 1_750_000_333)
    var session = Self.sampleSession()
    session.parked = true
    session.parkedActive = true
    session.updatePrimaryTerminal { $0.lastKnownBusy = true }
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.focusedSessionID = session.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
    }

    await store.send(.unparkSession(id: session.id)) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = false
        sessions[0].parkedActive = false
        sessions[0].updatePrimaryTerminal { $0.lastActivityAt = now }
      }
    }

    #expect(store.state.focusedSessionID == session.id)
    #expect(store.state.sessions[0].lastKnownBusy)
  }

  @Test(.dependencies) func snoozeSessionParksAsStandbyWithWakeDate() async {
    let now = Date(timeIntervalSince1970: 1_750_000_444)
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.terminalClient.send = { _ in }
    }

    await store.send(
      .snoozeSession(id: session.id, option: .laterToday, keepAlive: true, repositories: [])
    ) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = true
        sessions[0].parkedActive = true
        sessions[0].parkedUntil = now.addingTimeInterval(SnoozeOption.laterTodayInterval)
        sessions[0].updatePrimaryTerminal { $0.lastActivityAt = now }
      }
    }
    await store.finish()
  }

  @Test(.dependencies) func wakeSnoozedSessionsUnparksOnlyDueSessions() async {
    let now = Date(timeIntervalSince1970: 1_750_000_555)
    var due = Self.sampleSession()
    due.parked = true
    due.parkedUntil = now.addingTimeInterval(-1)
    var notYet = Self.sampleSession()
    notYet.parked = true
    notYet.parkedUntil = now.addingTimeInterval(3600)
    // A stale deadline on an already-unparked session must not touch it.
    var unparked = Self.sampleSession()
    unparked.parkedUntil = now.addingTimeInterval(-1)
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [due, notYet, unparked] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
    }

    await store.send(._wakeSnoozedSessions) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = false
        sessions[0].parkedUntil = nil
        sessions[0].wokeFromSnoozeAt = now
        sessions[0].updatePrimaryTerminal { $0.lastActivityAt = now }
      }
    }
  }

  @Test(.dependencies) func openingAWokenSessionClearsTheSnoozeMarker() async {
    var woken = Self.sampleSession()
    woken.wokeFromSnoozeAt = Date(timeIntervalSince1970: 1_750_000_666)
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [woken] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusSession(id: woken.id)) {
      $0.focusedSessionID = woken.id
      $0.$sessions.withLock { $0[0].wokeFromSnoozeAt = nil }
    }
  }

  @Test(.dependencies) func serverLifecycleStatusRequestedRunsStatusScript() async {
    let repositoryID = "/tmp/repo-lifecycle-status-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "API Server"
    )
    Self.configureServerLifecycle(
      repositoryID: repositoryID,
      statusScript: "status"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let calls = LockIsolated<[LifecycleCall]>([])

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Self.lifecycleTestDate)
      $0.serverLifecycleClient.run = { worktree, kind, script, context in
        let actualWorktreeID = await MainActor.run { worktree.id }
        let actualWorkingDirectory = await MainActor.run {
          worktree.workingDirectory.path(percentEncoded: false)
        }
        #expect(actualWorktreeID == worktreeID)
        #expect(actualWorkingDirectory == worktreeID)
        calls.withValue {
          $0.append(LifecycleCall(kind: kind, script: script, context: context))
        }
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "listening", stderr: "")
      }
    }

    await store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: false)) {
      $0.serverLifecycleLastCheckedAt[worktreeID] = Self.lifecycleTestDate
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .checking,
        detail: nil
      )
    }
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "listening",
        endpoints: []
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "listening"
      )
    }

    #expect(
      calls.value == [
        LifecycleCall(
          kind: .status,
          script: "status",
          context: Self.lifecycleContext(for: session, event: "status")
        ),
      ]
    )
  }

  // The status fan-out throttle: a board re-render re-requests status for every
  // visible card, so without a cooldown dozens of (expensive `go run …`) status
  // scripts fire at once and spike system load. A second *automatic* request
  // within the cooldown is a no-op; a manual refresh (`force`) bypasses it.
  @Test(.dependencies) func serverLifecycleStatusThrottlesAutomaticRequestsWithinCooldown() async {
    let repositoryID = "/tmp/repo-lifecycle-throttle-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "API Server"
    )
    Self.configureServerLifecycle(repositoryID: repositoryID, statusScript: "status")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let callCount = LockIsolated(0)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Self.lifecycleTestDate)
      $0.serverLifecycleClient.run = { _, _, _, _ in
        callCount.withValue { $0 += 1 }
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "listening", stderr: "")
      }
    }

    let checking = BoardFeature.ServerLifecycleViewState(
      workspacePath: worktreeID,
      name: "Dev server",
      status: .checking,
      detail: nil
    )
    let running = BoardFeature.ServerLifecycleViewState(
      workspacePath: worktreeID,
      name: "Dev server",
      status: .running,
      detail: "listening"
    )
    let response = BoardFeature.Action._serverLifecycleResponse(
      workspacePath: worktreeID,
      name: "Dev server",
      status: .running,
      detail: "listening",
      endpoints: []
    )

    // First automatic request runs the script and stamps the check time.
    await store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: false)) {
      $0.serverLifecycleLastCheckedAt[worktreeID] = Self.lifecycleTestDate
      $0.serverLifecycleByWorkspace[worktreeID] = checking
    }
    await store.receive(response) {
      $0.serverLifecycleByWorkspace[worktreeID] = running
    }

    // Second automatic request within the cooldown is dropped: no effect, no state change.
    await store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: false))

    // A manual refresh bypasses the cooldown and runs again.
    await store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: true)) {
      $0.serverLifecycleByWorkspace[worktreeID] = checking
    }
    await store.receive(response) {
      $0.serverLifecycleByWorkspace[worktreeID] = running
    }

    // First auto + manual force ran; the throttled one did not.
    #expect(callCount.value == 2)
  }

  @Test(.dependencies) func serverLifecycleStatusSurfacesPortsFromScriptOutput() async {
    let repositoryID = "/tmp/repo-lifecycle-ports-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "API Server"
    )
    Self.configureServerLifecycle(repositoryID: repositoryID, statusScript: "status")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Self.lifecycleTestDate)
      $0.serverLifecycleClient.run = { _, _, _, _ in
        ServerLifecycleScriptResult(
          exitCode: 0,
          stdout: "backend :8686 running\nfrontend :3606 running",
          stderr: ""
        )
      }
      // The status script's exit code is not trusted on its own; the ports it
      // named have to actually accept a connection for the server to read as up.
      $0.portReachabilityClient.isReachable = { _, _ in true }
    }

    let expected = [ServerEndpoint(port: 8686), ServerEndpoint(port: 3606)]
    await store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: false)) {
      $0.serverLifecycleLastCheckedAt[worktreeID] = Self.lifecycleTestDate
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .checking,
        detail: nil
      )
    }
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "backend :8686 running",
        endpoints: expected
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "backend :8686 running",
        endpoints: expected
      )
    }

    let lifecycle = store.state.serverLifecycleByWorkspace[worktreeID]
    #expect(lifecycle?.primaryEndpoint?.port == 3606)
    #expect(lifecycle?.tooltip.contains("Listening on :8686, :3606") == true)
  }

  // The regression: a `dev status` that prints its whole fleet as `stopped` still
  // exits 0. Trusting that exit code lit the chip green over a dead server; now a
  // status whose named ports refuse every connection reads as stopped.
  @Test(.dependencies) func serverLifecycleStatusReportsStoppedWhenNoPortIsListening() async {
    let repositoryID = "/tmp/repo-lifecycle-down-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "API Server"
    )
    Self.configureServerLifecycle(repositoryID: repositoryID, statusScript: "status")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Self.lifecycleTestDate)
      $0.serverLifecycleClient.run = { _, _, _, _ in
        ServerLifecycleScriptResult(
          exitCode: 0,
          stdout: "backend :8672 stopped\nfrontend :3592 stopped",
          stderr: ""
        )
      }
      $0.portReachabilityClient.isReachable = { _, _ in false }
    }

    await store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: false)) {
      $0.serverLifecycleLastCheckedAt[worktreeID] = Self.lifecycleTestDate
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .checking,
        detail: nil
      )
    }
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "backend :8672 stopped",
        endpoints: [ServerEndpoint(port: 8672), ServerEndpoint(port: 3592)]
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "backend :8672 stopped",
        endpoints: [ServerEndpoint(port: 8672), ServerEndpoint(port: 3592)]
      )
    }

    // A stopped server offers no link, whatever ports its status happened to name.
    #expect(store.state.serverLifecycleByWorkspace[worktreeID]?.linkableEndpoints.isEmpty == true)
  }

  // A stop script talks about teardown, so scanning it would resurrect the very
  // ports it just took down. The set is kept (for a later start) but a stopped
  // server offers no links.
  @Test(.dependencies) func serverLifecycleStopKeepsPortsButOffersNoLinks() async {
    let repositoryID = "/tmp/repo-lifecycle-stop-ports-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "API Server"
    )
    Self.configureServerLifecycle(repositoryID: repositoryID, stopScript: "stop")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let known = [ServerEndpoint(port: 3606)]
    state.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
      workspacePath: worktreeID,
      name: "Dev server",
      status: .running,
      detail: nil,
      endpoints: known
    )

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.serverLifecycleClient.run = { _, _, _, _ in
        ServerLifecycleScriptResult(exitCode: 0, stdout: "stopping :3606", stderr: "")
      }
    }

    await store.send(.serverLifecycleStopTapped(sessionID: session.id)) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopping,
        detail: nil,
        endpoints: known
      )
    }
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "stopping :3606",
        endpoints: []
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "stopping :3606",
        endpoints: known
      )
    }

    let lifecycle = store.state.serverLifecycleByWorkspace[worktreeID]
    #expect(lifecycle?.linkableEndpoints.isEmpty == true)
    #expect(lifecycle?.primaryEndpoint == nil)
  }

  @Test(.dependencies) func serverLifecycleStartTappedRunsStartScriptWithManualEvent() async {
    let repositoryID = "/tmp/repo-lifecycle-start-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "Web"
    )
    Self.configureServerLifecycle(
      repositoryID: repositoryID,
      startScript: "start"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let calls = LockIsolated<[LifecycleCall]>([])

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.serverLifecycleClient.run = { _, kind, script, context in
        calls.withValue {
          $0.append(LifecycleCall(kind: kind, script: script, context: context))
        }
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "started", stderr: "")
      }
    }

    await store.send(.serverLifecycleStartTapped(sessionID: session.id)) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .starting,
        detail: nil
      )
    }
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "started",
        endpoints: []
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "started"
      )
    }

    #expect(
      calls.value == [
        LifecycleCall(
          kind: .start,
          script: "start",
          context: Self.lifecycleContext(for: session, event: "manual_start")
        ),
      ]
    )
  }

  @Test(.dependencies) func removeSessionAutoStopsServerLifecycleWhenLastUnparkedSession() async {
    let repositoryID = "/tmp/repo-lifecycle-remove-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "API"
    )
    Self.configureServerLifecycle(
      repositoryID: repositoryID,
      stopScript: "stop"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.$trashedSessions.withLock { $0 = [] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let clock = TestClock()
    let calls = LockIsolated<[LifecycleCall]>([])

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
      $0.serverLifecycleClient.run = { _, kind, script, context in
        calls.withValue {
          $0.append(LifecycleCall(kind: kind, script: script, context: context))
        }
        try await clock.sleep(for: .seconds(1))
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "stopped", stderr: "")
      }
    }

    let expectedEntry = TrashedSession(
      session: session,
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: session.id)) {
      $0.$sessions.withLock { $0 = [] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopping,
        detail: nil
      )
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: repositoryID,
          worktreeID: worktreeID,
          deleteBackingWorktree: false,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
    await clock.advance(by: .seconds(1))
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "stopped",
        endpoints: []
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "stopped"
      )
    }

    #expect(
      calls.value == [
        LifecycleCall(
          kind: .stop,
          script: "stop",
          context: Self.lifecycleContext(for: session, event: "session_removed")
        ),
      ]
    )
  }

  @Test(.dependencies) func removeSessionDoesNotAutoStopServerLifecycleWhenSiblingStillUnparked() async {
    let repositoryID = "/tmp/repo-lifecycle-shared-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let removed = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000101")!,
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "One"
    )
    let sibling = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000102")!,
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "Two"
    )
    Self.configureServerLifecycle(
      repositoryID: repositoryID,
      stopScript: "stop"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [removed, sibling] }
    state.$trashedSessions.withLock { $0 = [] }
    let calls = LockIsolated<Int>(0)
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
      $0.serverLifecycleClient.run = { _, _, _, _ in
        calls.withValue { $0 += 1 }
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "", stderr: "")
      }
    }

    let expectedEntry = TrashedSession(
      session: removed,
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: removed.id)) {
      $0.$sessions.withLock { $0 = [sibling] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: removed.id,
          repositoryID: repositoryID,
          worktreeID: worktreeID,
          deleteBackingWorktree: false,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
    await store.finish()

    #expect(calls.value == 0)
  }

  @Test(.dependencies) func parkSessionAutoStopsServerLifecycle() async throws {
    let repositoryID = "/tmp/repo-lifecycle-park-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    let session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "Worker"
    )
    let repo = Repository(
      id: repositoryID,
      rootURL: URL(fileURLWithPath: repositoryID),
      name: "Repo",
      worktrees: []
    )
    Self.configureServerLifecycle(
      repositoryID: repositoryID,
      stopScript: "stop"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let now = Date(timeIntervalSince1970: 1_750_000_123)
    let clock = TestClock()
    let calls = LockIsolated<[LifecycleCall]>([])

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.serverLifecycleClient.run = { _, kind, script, context in
        calls.withValue {
          $0.append(LifecycleCall(kind: kind, script: script, context: context))
        }
        try await clock.sleep(for: .seconds(1))
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "stopped", stderr: "")
      }
    }

    await store.send(.parkSession(id: session.id, repositories: [repo])) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = true
        sessions[0].updatePrimaryTerminal {
          $0.lastKnownBusy = false
          $0.lastBusyTransitionAt = nil
          $0.lastActivityAt = now
        }
      }
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopping,
        detail: nil
      )
    }
    await clock.advance(by: .seconds(1))
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "stopped",
        endpoints: []
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .stopped,
        detail: "stopped"
      )
    }

    #expect(
      calls.value == [
        LifecycleCall(
          kind: .stop,
          script: "stop",
          context: Self.lifecycleContext(for: session, event: "parked")
        ),
      ]
    )
  }

  @Test(.dependencies) func unparkSessionAutoStartsServerLifecycle() async {
    let repositoryID = "/tmp/repo-lifecycle-unpark-\(UUID().uuidString)"
    let worktreeID = "\(repositoryID)/wt"
    var session = Self.sampleSession(
      repositoryID: repositoryID,
      worktreeID: worktreeID,
      displayName: "Worker"
    )
    session.parked = true
    Self.configureServerLifecycle(
      repositoryID: repositoryID,
      startScript: "start",
      autoStartOnUnpark: true
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let now = Date(timeIntervalSince1970: 1_750_000_456)
    let clock = TestClock()
    let calls = LockIsolated<[LifecycleCall]>([])

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.serverLifecycleClient.run = { _, kind, script, context in
        calls.withValue {
          $0.append(LifecycleCall(kind: kind, script: script, context: context))
        }
        try await clock.sleep(for: .seconds(1))
        return ServerLifecycleScriptResult(exitCode: 0, stdout: "started", stderr: "")
      }
    }

    await store.send(.unparkSession(id: session.id)) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = false
        sessions[0].updatePrimaryTerminal { $0.lastActivityAt = now }
      }
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .starting,
        detail: nil
      )
    }
    await clock.advance(by: .seconds(1))
    await store.receive(
      ._serverLifecycleResponse(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "started",
        endpoints: []
      )
    ) {
      $0.serverLifecycleByWorkspace[worktreeID] = BoardFeature.ServerLifecycleViewState(
        workspacePath: worktreeID,
        name: "Dev server",
        status: .running,
        detail: "started"
      )
    }

    #expect(
      calls.value == [
        LifecycleCall(
          kind: .start,
          script: "start",
          context: Self.lifecycleContext(for: session, event: "unparked")
        ),
      ]
    )
  }

  @Test(.dependencies) func removeSessionDropsItAndClearsFocusIfFocused() async {
    let session = Self.sampleSession()
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.focusedSessionID = session.id
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }

    let expectedEntry = TrashedSession(
      session: session,
      repositoryID: session.repositoryID,
      worktreeID: session.worktreeID,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: session.id)) {
      $0.$sessions.withLock { $0 = [] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
      $0.focusedSessionID = nil
    }
    // Repo-root sessions have no backing worktree cleanup.
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: session.repositoryID,
          worktreeID: session.worktreeID,
          deleteBackingWorktree: false,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  @Test(.dependencies) func removeSessionDeletesOwnedWorktreeImmediately() async {
    let session = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      removeBackingWorktreeOnDelete: true
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }

    let expectedEntry = TrashedSession(
      session: session,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: session.id)) {
      $0.$sessions.withLock { $0 = [] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo/wt-1",
          deleteBackingWorktree: true,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  @Test(.dependencies) func requestRemoveSessionChecksOwnedWorktreeAndProceedsWhenClean() async {
    let session = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      removeBackingWorktreeOnDelete: true
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.$trashedSessions.withLock { $0 = [] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let clock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
      $0.gitClient.statusPorcelain = { url in
        try await clock.sleep(for: .seconds(1))
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        #expect(path == "/tmp/repo/wt-1")
        return ""
      }
    }

    let expectedEntry = TrashedSession(
      session: session,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.requestRemoveSession(id: session.id))
    await clock.advance(by: .seconds(1))
    await store.receive(
      ._sessionRemovalDirtyCheckResponse(
        id: session.id,
        dirtyWorkspaces: [],
        checkFailures: []
      )
    ) {
      $0.$sessions.withLock { $0 = [] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo/wt-1",
          deleteBackingWorktree: true,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  @Test(.dependencies) func requestRemoveSessionPromptsWhenOwnedWorktreeIsDirty() async {
    let session = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      removeBackingWorktreeOnDelete: true
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.$trashedSessions.withLock { $0 = [] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let dirtyWorkspace = BoardFeature.DirtyRemovalWorkspace(
      path: "/tmp/repo/wt-1",
      files: [
        ChangedFile(path: "Sources/App.swift", status: .modified),
        ChangedFile(path: "notes.md", status: .untracked),
      ]
    )

    let clock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
      $0.gitClient.statusPorcelain = { url in
        try await clock.sleep(for: .seconds(1))
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        #expect(path == "/tmp/repo/wt-1")
        return " M Sources/App.swift\0?? notes.md\0"
      }
    }

    let expectedConfirmation = BoardFeature.DirtySessionRemovalConfirmationState(
      sessionID: session.id,
      displayName: session.displayName,
      dirtyWorkspaces: [dirtyWorkspace],
      checkFailures: []
    )
    let expectedEntry = TrashedSession(
      session: session,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )

    await store.send(.requestRemoveSession(id: session.id))
    await clock.advance(by: .seconds(1))
    await store.receive(
      ._sessionRemovalDirtyCheckResponse(
        id: session.id,
        dirtyWorkspaces: [dirtyWorkspace],
        checkFailures: []
      )
    ) {
      $0.dirtySessionRemovalConfirmation = expectedConfirmation
    }
    await store.send(.confirmDirtySessionRemoval(id: session.id)) {
      $0.dirtySessionRemovalConfirmation = nil
      $0.$sessions.withLock { $0 = [] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo/wt-1",
          deleteBackingWorktree: true,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  @Test(.dependencies) func dirtyRemovalPromptsQueueOneAtATime() async {
    let first = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      removeBackingWorktreeOnDelete: true
    )
    let second = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-2",
      removeBackingWorktreeOnDelete: true
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [first, second] }
    state.$trashedSessions.withLock { $0 = [] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let dirtyFile = ChangedFile(path: "notes.md", status: .untracked)
    let firstWorkspace = BoardFeature.DirtyRemovalWorkspace(path: "/tmp/repo/wt-1", files: [dirtyFile])
    let secondWorkspace = BoardFeature.DirtyRemovalWorkspace(path: "/tmp/repo/wt-2", files: [dirtyFile])
    let firstPrompt = BoardFeature.DirtySessionRemovalConfirmationState(
      sessionID: first.id,
      displayName: first.displayName,
      dirtyWorkspaces: [firstWorkspace],
      checkFailures: []
    )
    let secondPrompt = BoardFeature.DirtySessionRemovalConfirmationState(
      sessionID: second.id,
      displayName: second.displayName,
      dirtyWorkspaces: [secondWorkspace],
      checkFailures: []
    )

    let clock = TestClock()
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
      $0.continuousClock = clock
    }

    await store.send(
      ._sessionRemovalDirtyCheckResponse(id: first.id, dirtyWorkspaces: [firstWorkspace], checkFailures: [])
    ) {
      $0.dirtySessionRemovalConfirmation = firstPrompt
    }
    await store.send(
      ._sessionRemovalDirtyCheckResponse(id: second.id, dirtyWorkspaces: [secondWorkspace], checkFailures: [])
    ) {
      $0.queuedDirtySessionRemovals = [secondPrompt]
    }
    // Cancel the first; the alert binding's trailing dismiss is a no-op.
    await store.send(.dismissDirtySessionRemovalConfirmation) {
      $0.dirtySessionRemovalConfirmation = nil
    }
    await store.send(.dismissDirtySessionRemovalConfirmation)
    await clock.advance(by: BoardFeature.dirtyRemovalPresentGap)
    await store.receive(._presentNextDirtySessionRemoval) {
      $0.queuedDirtySessionRemovals = []
      $0.dirtySessionRemovalConfirmation = secondPrompt
    }
    await store.send(.confirmDirtySessionRemoval(id: second.id)) {
      $0.dirtySessionRemovalConfirmation = nil
      $0.$sessions.withLock { $0 = [first] }
      $0.$trashedSessions.withLock {
        $0 = [
          TrashedSession(
            session: second,
            repositoryID: "/tmp/repo",
            worktreeID: "/tmp/repo/wt-2",
            deleteBackingWorktree: false,
            additionalWorktreeIDsToDelete: [],
            trashedAt: trashedAt
          ),
        ]
      }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: second.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo/wt-2",
          deleteBackingWorktree: true,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  @Test(.dependencies) func removeSessionKeepsSharedOwnedWorktree() async {
    let worktreeID = "/tmp/repo/wt-1"
    let removed = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      removeBackingWorktreeOnDelete: true
    )
    let sibling = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      removeBackingWorktreeOnDelete: true
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [removed, sibling] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }

    // Captured `deleteBackingWorktree=false` in trash because the
    // sibling session still references the same worktree at trash time.
    let expectedEntry = TrashedSession(
      session: removed,
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: removed.id)) {
      $0.$sessions.withLock { sessions in
        sessions = [sibling]
      }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: removed.id,
          repositoryID: "/tmp/repo",
          worktreeID: worktreeID,
          deleteBackingWorktree: false,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  @Test(.dependencies) func requestRemoveFocusedSessionAdvancesToNextCard() async {
    // Removing the focused card while stepping through a bucket should land
    // on the recorded advance target instead of bouncing back to the board.
    let worktreeID = "/tmp/repo/wt-advance"
    let removed = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!,
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      displayName: "Removed",
      removeBackingWorktreeOnDelete: true
    )
    let next = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!,
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      displayName: "Next",
      removeBackingWorktreeOnDelete: true
    )
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [removed, next] }
    state.focusedSessionID = removed.id
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }
    // The wrapper re-dispatches `.requestRemoveSession`, which fans out to
    // the trash/delegate effects already covered elsewhere. Focus on the
    // advance behaviour rather than every downstream mutation.
    store.exhaustivity = .off

    await store.send(.requestRemoveFocusedSession(id: removed.id, advanceTo: next.id))
    await store.receive(.requestRemoveSession(id: removed.id))
    await store.skipReceivedActions()

    #expect(store.state.sessions.map(\.id) == [next.id])
    #expect(store.state.focusedSessionID == next.id)
    #expect(store.state.pendingRemovalAdvanceTarget == nil)
  }

  @Test(.dependencies) func requestRemoveFocusedSessionFallsBackToBoardWhenTargetGone() async {
    // A nil/stale advance target keeps the old behaviour: drop to the board.
    let worktreeID = "/tmp/repo/wt-fallback"
    let removed = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!,
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      displayName: "Removed",
      removeBackingWorktreeOnDelete: true
    )
    let sibling = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!,
      repositoryID: "/tmp/repo",
      worktreeID: worktreeID,
      displayName: "Sibling",
      removeBackingWorktreeOnDelete: true
    )
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [removed, sibling] }
    state.focusedSessionID = removed.id
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }
    store.exhaustivity = .off

    // Advance target points at a session that does not exist → board.
    let ghost = UUID(uuidString: "00000000-0000-0000-0000-0000000000BF")!
    await store.send(.requestRemoveFocusedSession(id: removed.id, advanceTo: ghost))
    await store.receive(.requestRemoveSession(id: removed.id))
    await store.skipReceivedActions()

    #expect(store.state.sessions.map(\.id) == [sibling.id])
    #expect(store.state.focusedSessionID == nil)
    #expect(store.state.pendingRemovalAdvanceTarget == nil)
  }

  @Test(.dependencies, arguments: [
    BoardFeature.PutAwayMode.park,
    .standby,
    .snooze(.tomorrowMorning, keepAlive: true),
  ])
  func putAwayFocusedSessionAdvancesToNextCard(mode: BoardFeature.PutAwayMode) async {
    // Park / Standby / Snooze from full screen steps to the next card in the
    // bucket, like Remove does, instead of dropping to the board.
    let current = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!,
      displayName: "Current"
    )
    let next = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!,
      displayName: "Next"
    )
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [current, next] }
    state.focusedSessionID = current.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(
      .putAwayFocusedSession(id: current.id, mode: mode, advanceTo: next.id, repositories: [])
    )
    await store.finish()

    #expect(store.state.sessions.first { $0.id == current.id }?.parked == true)
    #expect(store.state.focusedSessionID == next.id)
  }

  @Test(.dependencies) func putAwayFocusedSessionDropsToBoardWithoutTarget() async {
    let current = Self.sampleSession(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!,
      displayName: "Current"
    )
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [current] }
    state.focusedSessionID = current.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    let ghost = UUID(uuidString: "00000000-0000-0000-0000-0000000000DF")!
    await store.send(
      .putAwayFocusedSession(id: current.id, mode: .park, advanceTo: ghost, repositories: [])
    )
    await store.finish()

    #expect(store.state.sessions[0].parked)
    #expect(store.state.focusedSessionID == nil)
  }

  @Test(.dependencies) func removeSessionDeletesConvertedWorktreeImmediately() async {
    // A repo-root session that used the "convert to worktree" popover
    // has `worktreeID == repositoryID` but a divergent
    // `currentWorkspacePath`. The trash entry keeps recoverable card
    // metadata only; cleanup is dispatched immediately.
    let session = AgentSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo",
      currentWorkspacePath: "/tmp/repo/worktrees/feature-x",
      agent: .claude,
      initialPrompt: "Work on feature X"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }

    let expectedEntry = TrashedSession(
      session: session,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo",
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: session.id)) {
      $0.$sessions.withLock { $0 = [] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo",
          deleteBackingWorktree: false,
          additionalWorktreeIDsToDelete: ["/tmp/repo/worktrees/feature-x"]
        )
      )
    )
  }

  @Test(.dependencies) func removeSessionKeepsConvertedWorktreeIfSharedWithOtherSession() async {
    let convertedPath = "/tmp/repo/worktrees/shared-x"
    let converter = AgentSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo",
      currentWorkspacePath: convertedPath,
      agent: .claude,
      initialPrompt: "Original"
    )
    let sibling = AgentSession(
      repositoryID: "/tmp/repo",
      worktreeID: convertedPath,
      agent: .claude,
      initialPrompt: "Sibling"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [converter, sibling] }
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(trashedAt)
    }

    let expectedEntry = TrashedSession(
      session: converter,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo",
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    await store.send(.removeSession(id: converter.id)) {
      $0.$sessions.withLock { $0 = [sibling] }
      $0.$trashedSessions.withLock { $0 = [expectedEntry] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: converter.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo",
          deleteBackingWorktree: false,
          additionalWorktreeIDsToDelete: []
        )
      )
    )
  }

  // MARK: - Trash flow

  @Test(.dependencies) func restoreFromTrashBringsSessionBack() async {
    let session = Self.sampleSession()
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let entry = TrashedSession(
      session: session,
      repositoryID: session.repositoryID,
      worktreeID: session.worktreeID,
      deleteBackingWorktree: true,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    let state = BoardFeature.State()
    state.$trashedSessions.withLock { $0 = [entry] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    // Repo-root session (worktreeID == repositoryID): no backing worktree to
    // recreate, so restore is a pure state move with no git effect.
    await store.send(.restoreFromTrash(id: session.id, repositories: [])) {
      $0.$trashedSessions.withLock { $0 = [] }
      $0.$sessions.withLock { $0 = [session] }
    }
  }

  @Test(.dependencies) func restoreFromTrashRecreatesDeletedOwnedWorktree() async {
    // Owns-worktree session whose checkout was deleted at trash time. These
    // /tmp paths don't exist, so restore must re-add the worktree from its
    // branch at the exact original path (`worktreeID`) — otherwise a later
    // Resume launches `claude --resume` in the wrong cwd and can't find the
    // conversation.
    let repoRoot = "/tmp/supacool-restore-\(UUID().uuidString)"
    let worktreePath = "\(repoRoot)-wt/cen-8189-demo"
    let session = Self.sampleSession(
      repositoryID: repoRoot,
      worktreeID: worktreePath,
      removeBackingWorktreeOnDelete: true
    )
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "Repo",
      worktrees: []
    )
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let entry = TrashedSession(
      session: session,
      repositoryID: repoRoot,
      worktreeID: worktreePath,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: trashedAt
    )
    let state = BoardFeature.State()
    state.$trashedSessions.withLock { $0 = [entry] }

    struct RecreateCall: Equatable {
      let branch: String
      let repoRoot: URL
      let target: URL
    }
    let recreated = LockIsolated<[RecreateCall]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.gitClient.createWorktreeForExistingBranch = { branch, root, base in
        // No directoryHint: keeps the URL slash-free so it compares equal to
        // `URL(fileURLWithPath: worktreePath)`.
        let target = base.appending(path: branch).standardizedFileURL
        recreated.withValue {
          $0.append(RecreateCall(branch: branch, repoRoot: root, target: target))
        }
        return Worktree(
          id: worktreePath,
          name: branch,
          detail: "",
          workingDirectory: URL(fileURLWithPath: worktreePath),
          repositoryRootURL: root
        )
      }
    }

    await store.send(.restoreFromTrash(id: session.id, repositories: [repository])) {
      $0.$trashedSessions.withLock { $0 = [] }
      $0.$sessions.withLock { $0 = [session] }
    }
    await store.finish()

    #expect(recreated.value.count == 1)
    #expect(recreated.value.first?.branch == "cen-8189-demo")
    #expect(recreated.value.first?.repoRoot == URL(fileURLWithPath: repoRoot))
    // The recreate targets the *exact* original worktree path — the crux of
    // the fix, since `claude --resume` is scoped to that directory's hash.
    #expect(
      recreated.value.first?.target == URL(fileURLWithPath: worktreePath).standardizedFileURL
    )
  }

  @Test(.dependencies) func resumeDetachedSessionRecreatesMissingWorktreeThenLaunches() async throws {
    // Owns-worktree session, checkout gone (trash → restore, or a manual
    // rm -rf). The resume guard must recreate the directory *before* injecting
    // the resume command so it lands in the right cwd.
    let sessionID = UUID()
    let repoRoot = "/tmp/supacool-resume-\(UUID().uuidString)"
    let worktreePath = "\(repoRoot)-wt/cen-8189-demo"
    var session = Self.sampleSession(
      id: sessionID,
      repositoryID: repoRoot,
      worktreeID: worktreePath,
      removeBackingWorktreeOnDelete: true
    )
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "native-session-123" }
    session.parked = true
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let recreatedTargets = LockIsolated<[URL]>([])
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.gitClient.createWorktreeForExistingBranch = { branch, root, base in
        // No directoryHint: keeps the URL slash-free so it compares equal to
        // `URL(fileURLWithPath: worktreePath)`.
        let target = base.appending(path: branch).standardizedFileURL
        recreatedTargets.withValue { $0.append(target) }
        return Worktree(
          id: worktreePath,
          name: branch,
          detail: "",
          workingDirectory: URL(fileURLWithPath: worktreePath),
          repositoryRootURL: root
        )
      }
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.send(.sessionTabPresenceObserved(id: sessionID, exists: true))
    await store.finish()

    // Recreated at the exact original path, and the launch still happened.
    #expect(
      recreatedTargets.value == [URL(fileURLWithPath: worktreePath).standardizedFileURL]
    )
    let command = try #require(sentCommands.value.first)
    guard case .createTabWithInput(let worktree, let input, _, let id) = command else {
      Issue.record("Expected createTabWithInput command, got \(command)")
      return
    }
    #expect(
      worktree.workingDirectory.standardizedFileURL
        == URL(fileURLWithPath: worktreePath).standardizedFileURL
    )
    #expect(input.contains("native-session-123"))
    #expect(id == sessionID)
  }

  @Test(.dependencies) func resumeDetachedSessionFailsWhenWorktreeCannotBeRecreated() async {
    // Branch was deleted too — recreate throws. Resume must fail loudly
    // rather than launch `claude --resume` into a fallback cwd where it
    // reports the opaque "No conversation found".
    struct RecreateFailed: Error {}
    let sessionID = UUID()
    let repoRoot = "/tmp/supacool-resume-fail-\(UUID().uuidString)"
    let worktreePath = "\(repoRoot)-wt/cen-8189-demo"
    var session = Self.sampleSession(
      id: sessionID,
      repositoryID: repoRoot,
      worktreeID: worktreePath,
      removeBackingWorktreeOnDelete: true
    )
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "native-session-123" }
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      // Branch gone everywhere: local checkout, remote fetch, and the
      // fresh-branch fallback all fail — only then does resume surface an error.
      $0.gitClient.createWorktreeForExistingBranch = { _, _, _ in throw RecreateFailed() }
      $0.gitClient.remoteNames = { _ in [] }
      $0.gitClient.automaticWorktreeBaseRef = { _ in nil }
      $0.gitClient.createWorktree = { _, _, _, _, _, _ in throw RecreateFailed() }
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.receive(\.resumeFailed)
    await store.finish()

    // Never launched into the wrong directory.
    #expect(sentCommands.value.isEmpty)
    // …and the failure is actually visible: a red tray card, not just a log
    // line. Tapping it focuses the session so the user can Rerun.
    let card = store.state.trayCards[id: sessionID]
    guard case .sessionResumeFailed(let cardSessionID, _, let message)? = card?.kind else {
      Issue.record("Expected a sessionResumeFailed tray card, got \(String(describing: card?.kind))")
      return
    }
    #expect(cardSessionID == sessionID)
    #expect(message.contains("couldn't be recreated"))
  }

  @Test func concurrentWorktreeRecreationsForOnePathShareOneRun() async {
    // Double Resume during a slow recovery used to run git twice; the loser's
    // `wt sw` hit the winner's half-made branch ("branch exists without worktree").
    struct BranchGone: Error {}
    let repoRoot = "/tmp/supacool-recreate-race-\(UUID().uuidString)"
    let worktreeURL = URL(fileURLWithPath: "\(repoRoot)-wt/neoAsAsistent")
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "Repo",
      worktrees: []
    )
    let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
    let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
    let createCalls = LockIsolated(0)
    var gitClient = GitClientDependency.testValue
    gitClient.createWorktreeForExistingBranch = { _, _, _ in throw BranchGone() }
    gitClient.remoteNames = { _ in [] }
    gitClient.automaticWorktreeBaseRef = { _ in "origin/main" }
    gitClient.createWorktree = { name, root, base, _, _, _ in
      createCalls.withValue { $0 += 1 }
      enteredContinuation.yield()
      for await _ in release { break }
      return Worktree(
        id: base.appending(path: name).path(percentEncoded: false),
        name: name,
        detail: "",
        workingDirectory: base.appending(path: name),
        repositoryRootURL: root
      )
    }
    let client = gitClient

    let first = Task {
      await BoardFeature.recreateWorktreeIfMissing(at: worktreeURL, repository: repository, gitClient: client)
    }
    for await _ in entered { break }
    let second = Task {
      await BoardFeature.recreateWorktreeIfMissing(at: worktreeURL, repository: repository, gitClient: client)
    }
    await Task.megaYield()
    releaseContinuation.yield()
    releaseContinuation.finish()

    #expect(await first.value == nil)
    #expect(await second.value == nil)
    #expect(createCalls.value == 1)
  }

  @Test(.dependencies) func resumeRecreatesFreshCheckoutWhenBranchIsGone() async throws {
    // Branch was deleted and never lived on a remote (local scratch branch, or
    // its PR merged under a different name). The exact content is gone, but the
    // agent transcript is keyed by the worktree *path* — so we recreate a fresh
    // checkout at the exact original path and let `--resume` find the
    // conversation instead of dead-ending the user.
    let sessionID = UUID()
    let repoRoot = "/tmp/supacool-fresh-recreate-\(UUID().uuidString)"
    let worktreePath = "\(repoRoot)-wt/busyTab"
    var session = Self.sampleSession(
      id: sessionID,
      repositoryID: repoRoot,
      worktreeID: worktreePath,
      removeBackingWorktreeOnDelete: true
    )
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "native-session-777" }
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let freshBranches = LockIsolated<[String]>([])
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      // Exact-branch checkout fails (branch gone locally and on the remote),
      // so the fresh-branch fallback takes over and succeeds.
      $0.gitClient.createWorktreeForExistingBranch = { _, _, _ in throw CancellationError() }
      $0.gitClient.remoteNames = { _ in [] }
      $0.gitClient.automaticWorktreeBaseRef = { _ in "origin/main" }
      $0.gitClient.createWorktree = { name, root, base, _, _, _ in
        freshBranches.withValue { $0.append(name) }
        return Worktree(
          id: worktreePath,
          name: name,
          detail: "",
          workingDirectory: base.appending(path: name).standardizedFileURL,
          repositoryRootURL: root
        )
      }
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.finish()

    // Recreated a fresh branch of the same name…
    #expect(freshBranches.value == ["busyTab"])
    // …and actually launched the resume into the recreated directory, keyed to
    // the captured native session id — no failure tray card.
    #expect(store.state.trayCards[id: sessionID] == nil)
    let command = try #require(sentCommands.value.first)
    guard case .createTabWithInput(let worktree, let input, _, let id) = command else {
      Issue.record("Expected createTabWithInput command, got \(command)")
      return
    }
    #expect(
      worktree.workingDirectory.standardizedFileURL
        == URL(fileURLWithPath: worktreePath).standardizedFileURL
    )
    #expect(input.contains("native-session-777"))
    #expect(id == sessionID)
  }

  @Test(.dependencies) func resumePickerRecreatesMissingWorktreeThenLaunches() async throws {
    // The picker has the same cwd sensitivity as the captured-id path: it only
    // lists conversations for the current directory's project, so from a
    // fallback cwd it would show an empty or wrong list.
    let sessionID = UUID()
    let repoRoot = "/tmp/supacool-picker-\(UUID().uuidString)"
    let worktreePath = "\(repoRoot)-wt/cen-8189-demo"
    var session = Self.sampleSession(
      id: sessionID,
      repositoryID: repoRoot,
      worktreeID: worktreePath,
      removeBackingWorktreeOnDelete: true
    )
    session.updatePrimaryTerminal { $0.agentNativeSessionID = nil }
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let recreatedTargets = LockIsolated<[URL]>([])
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.gitClient.createWorktreeForExistingBranch = { branch, root, base in
        recreatedTargets.withValue {
          $0.append(base.appending(path: branch).standardizedFileURL)
        }
        return Worktree(
          id: worktreePath,
          name: branch,
          detail: "",
          workingDirectory: URL(fileURLWithPath: worktreePath),
          repositoryRootURL: root
        )
      }
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSessionWithPicker(id: sessionID, repositories: [repository]))
    await store.send(.sessionTabPresenceObserved(id: sessionID, exists: true))
    await store.finish()

    #expect(recreatedTargets.value == [URL(fileURLWithPath: worktreePath).standardizedFileURL])
    let command = try #require(sentCommands.value.first)
    guard case .createTabWithInput(let worktree, _, _, let id) = command else {
      Issue.record("Expected createTabWithInput command, got \(command)")
      return
    }
    #expect(
      worktree.workingDirectory.standardizedFileURL
        == URL(fileURLWithPath: worktreePath).standardizedFileURL
    )
    #expect(id == sessionID)
  }

  // MARK: - Multi-agent resume

  @Test(.dependencies) func resumeDetachedSessionResumesSecondaryAgents() async throws {
    let sessionID = UUID()
    let auxTabID = UUID()
    let paneID = UUID()
    let unresumableID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "primary-native-1" }
    // A codex agent in its own aux tab, an adopted claude pane in the
    // primary tab, and an agent whose CLI supports no resume (skipped).
    session.terminals.append(
      SessionTerminal(
        id: auxTabID, role: .agent, agent: .codex, agentNativeSessionID: "codex-native-1"
      )
    )
    session.terminals.append(
      SessionTerminal(
        id: paneID, role: .agent, hostTabID: sessionID, agent: .claude,
        agentNativeSessionID: "pane-native-1"
      )
    )
    session.terminals.append(
      SessionTerminal(
        id: unresumableID, role: .agent, agent: AgentRegistry.lookupOrPlaceholder(for: "no-resume-agent")
      )
    )
    let repository = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.terminalClient.tabExists = { _, _ in true }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.finish()

    let commands = sentCommands.value
    // Primary first, then the aux tab, then the pane split, then the
    // final select back to the primary tab.
    guard commands.count == 4 else {
      Issue.record("Expected 4 commands, got \(commands)")
      return
    }
    guard case .createTabWithInput(_, let primaryInput, _, let primaryTabID) = commands[0] else {
      Issue.record("Expected primary createTabWithInput, got \(commands[0])")
      return
    }
    #expect(primaryInput.contains("primary-native-1"))
    #expect(primaryTabID == sessionID)
    guard case .createTabWithInput(_, let auxInput, _, let auxID) = commands[1] else {
      Issue.record("Expected aux createTabWithInput, got \(commands[1])")
      return
    }
    #expect(auxInput.contains("codex-native-1"))
    #expect(auxID == auxTabID)
    guard
      case .splitTabWithInput(_, let hostTabID, _, let paneInput, let paneSurfaceID) = commands[2]
    else {
      Issue.record("Expected splitTabWithInput, got \(commands[2])")
      return
    }
    #expect(hostTabID == TerminalTabID(rawValue: sessionID))
    #expect(paneInput?.contains("pane-native-1") == true)
    #expect(paneSurfaceID == paneID)
    guard case .selectTab(_, let selectedTabID) = commands[3] else {
      Issue.record("Expected selectTab, got \(commands[3])")
      return
    }
    #expect(selectedTabID == TerminalTabID(rawValue: sessionID))
    // All terminals' stale busy flags were reset.
    #expect(store.state.sessions[0].anyAgentTerminalKnownBusy == false)
  }

  @Test(.dependencies) func resumeFlattensPaneWhenHostTabIsMissing() async {
    let sessionID = UUID()
    let hostTabID = UUID()
    let paneID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "primary-native-1" }
    // Pane hosted by a tab that will NOT come back (e.g. its shell aux
    // terminal was removed and the snapshot lost).
    session.terminals.append(
      SessionTerminal(
        id: paneID, role: .agent, hostTabID: hostTabID, agent: .claude,
        agentNativeSessionID: "pane-native-1"
      )
    )
    let repository = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.terminalClient.tabExists = { _, _ in false }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.finish()

    // The pane came back as its own tab under its terminal id…
    let flattened = sentCommands.value.contains { command in
      if case .createTabWithInput(_, let input, _, let id) = command {
        return id == paneID && input.contains("pane-native-1")
      }
      return false
    }
    #expect(flattened)
    // …and the record was fixed up to a tab terminal.
    #expect(store.state.sessions[0].terminal(id: paneID)?.hostTabID == nil)
  }

  @Test(.dependencies) func resumeRecoversMissingSecondaryIDFromAgentSessionStore() async {
    let sessionID = UUID()
    let reviewerID = UUID()
    let createdAt = Date(timeIntervalSince1970: 1_790_000_000)
    var session = Self.sampleSession(id: sessionID)
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "primary-native-1" }
    // A Codex reviewer whose hooks never reached its tab: no captured id.
    session.terminals.append(
      SessionTerminal(
        id: reviewerID, role: .agent, agent: .codex, initialPrompt: "Review these pull requests",
        displayName: "Reviewer", createdAt: createdAt
      )
    )
    let repository = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let queries = LockIsolated<[NativeSessionLocatorClient.Query]>([])
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.terminalClient.tabExists = { _, _ in true }
      $0[NativeSessionLocatorClient.self].locate = { query in
        queries.withValue { $0.append(query) }
        return "codex-recovered-1"
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.finish()

    #expect(
      queries.value == [
        NativeSessionLocatorClient.Query(
          agentID: "codex",
          workingDirectory: "/tmp/repo",
          initialPrompt: "Review these pull requests",
          createdAt: createdAt
        ),
      ]
    )
    let reviewerInput = sentCommands.value.compactMap { command -> String? in
      if case .createTabWithInput(_, let input, _, let id) = command, id == reviewerID { return input }
      return nil
    }
    #expect(reviewerInput.count == 1)
    #expect(reviewerInput.first?.contains("resume 'codex-recovered-1' --no-daemon") == true)
    // Persisted, so the next Resume needs no lookup.
    #expect(store.state.sessions[0].terminal(id: reviewerID)?.agentNativeSessionID == "codex-recovered-1")
  }

  @Test(.dependencies) func resumeOpensPickerForSecondaryWithoutAnyID() async {
    let sessionID = UUID()
    let reviewerID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.updatePrimaryTerminal { $0.agentNativeSessionID = "primary-native-1" }
    session.terminals.append(
      SessionTerminal(id: reviewerID, role: .agent, agent: .codex, initialPrompt: "Review")
    )
    let repository = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.terminalClient.tabExists = { _, _ in true }
      $0[NativeSessionLocatorClient.self].locate = { _ in nil }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repository]))
    await store.finish()

    // The reviewer comes back as Codex's resume picker, not as a blank
    // shell and not skipped.
    let reviewerInput = sentCommands.value.compactMap { command -> String? in
      if case .createTabWithInput(_, let input, _, let id) = command, id == reviewerID { return input }
      return nil
    }
    #expect(reviewerInput.count == 1)
    #expect(reviewerInput.first?.hasPrefix("codex resume --no-daemon") == true)
    #expect(store.state.sessions[0].terminal(id: reviewerID)?.agentNativeSessionID == nil)
  }

  @Test func collectAuxiliaryReattachJobsSkipsPanesAndResumableAgents() {
    let sessionID = UUID()
    var session = Self.sampleSession(id: sessionID)
    let shellTabID = UUID()
    let resumableAgentTabID = UUID()
    let pickerAgentTabID = UUID()
    let unresumableAgentTabID = UUID()
    let paneID = UUID()
    session.terminals.append(SessionTerminal(id: shellTabID, role: .shell))
    session.terminals.append(
      SessionTerminal(
        id: resumableAgentTabID, role: .agent, agent: .codex, agentNativeSessionID: "codex-1"
      )
    )
    // No captured id, but Codex has a resume picker: Resume owns it.
    session.terminals.append(
      SessionTerminal(id: pickerAgentTabID, role: .agent, agent: .codex)
    )
    session.terminals.append(
      SessionTerminal(
        id: unresumableAgentTabID, role: .agent,
        agent: AgentRegistry.lookupOrPlaceholder(for: "no-resume-agent")
      )
    )
    session.terminals.append(
      SessionTerminal(
        id: paneID, role: .agent, hostTabID: sessionID, agent: .claude,
        agentNativeSessionID: "pane-1"
      )
    )
    let repository = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )

    let jobs = BoardFeature.collectAuxiliaryReattachJobs(
      sessions: [session],
      repositories: [repository]
    )
    // Shell tab reattaches; an agent Resume can't bring back reattaches as
    // a shell; agents resumable by id or picker belong to Resume (a blank
    // shell would spend their tab id); the pane must never become a tab.
    #expect(jobs.map(\.tabID) == [shellTabID, unresumableAgentTabID])
  }

  @Test(.dependencies) func deleteFromTrashFiresCapturedCleanup() async {
    let session = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      removeBackingWorktreeOnDelete: true
    )
    let trashedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let entry = TrashedSession(
      session: session,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo/wt-1",
      deleteBackingWorktree: true,
      additionalWorktreeIDsToDelete: ["/tmp/repo/extra"],
      trashedAt: trashedAt
    )
    let state = BoardFeature.State()
    state.$trashedSessions.withLock { $0 = [entry] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.deleteFromTrash(id: session.id)) {
      $0.$trashedSessions.withLock { $0 = [] }
    }
    await store.receive(
      .delegate(
        .sessionRemoved(
          sessionID: session.id,
          repositoryID: "/tmp/repo",
          worktreeID: "/tmp/repo/wt-1",
          deleteBackingWorktree: true,
          additionalWorktreeIDsToDelete: ["/tmp/repo/extra"]
        )
      )
    )
  }

  @Test(.dependencies) func sweepExpiredTrashRemovesEntriesPastWindow() async {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let fresh = Self.sampleSession()
    let stale = Self.sampleSession()
    let staleEntry = TrashedSession(
      session: stale,
      repositoryID: stale.repositoryID,
      worktreeID: stale.worktreeID,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      // Trashed 4 days ago — past the 3-day window.
      trashedAt: now.addingTimeInterval(-4 * 24 * 60 * 60)
    )
    let freshEntry = TrashedSession(
      session: fresh,
      repositoryID: fresh.repositoryID,
      worktreeID: fresh.worktreeID,
      deleteBackingWorktree: false,
      additionalWorktreeIDsToDelete: [],
      trashedAt: now.addingTimeInterval(-1 * 24 * 60 * 60)
    )
    let state = BoardFeature.State()
    state.$trashedSessions.withLock { $0 = [staleEntry, freshEntry] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
    }
    // Off-exhaustivity: sweep dispatches one .deleteFromTrash → one
    // .delegate.sessionRemoved → state mutations on @Shared trash.
    // Asserting the final state is enough; the precise interleaving
    // varies by .merge ordering.
    store.exhaustivity = .off

    await store.send(._sweepExpiredTrash)
    await store.receive(\.deleteFromTrash)
    await store.receive(\.delegate.sessionRemoved)
    #expect(store.state.trashedSessions.map(\.id) == [freshEntry.id])
  }

  @Test(.dependencies) func markCompletedOnceSetsFlag() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.markSessionCompletedOnce(id: session.id)) {
      $0.$sessions.withLock {
        $0[0].updatePrimaryTerminal { $0.hasCompletedAtLeastOnce = true }
      }
    }

    // Second call is a no-op — flag is already set and lastActivityAt stays.
    await store.send(.markSessionCompletedOnce(id: session.id))
  }

  @Test(.dependencies) func priorityTerminationPresentsAlertAndDelegates() async {
    let session = Self.sampleSession(displayName: "Deploy fix", isPriority: true)
    let alertID = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.uuid = .constant(alertID)
    }

    await store.send(.prioritySessionTerminated(id: session.id, status: .interrupted)) {
      $0.priorityTerminationAlert = BoardFeature.PriorityTerminationAlertState(
        id: alertID,
        sessionID: session.id,
        displayName: "Deploy fix",
        status: .interrupted
      )
    }
    await store.receive(
      .delegate(
        .prioritySessionTerminated(
          sessionID: session.id,
          title: "Priority session terminated",
          body: "Deploy fix stopped while the agent was still working."
        )
      )
    )
  }

  @Test(.dependencies) func priorityTerminationIgnoresNonPrioritySessions() async {
    let session = Self.sampleSession(displayName: "Regular session", isPriority: false)
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.prioritySessionTerminated(id: session.id, status: .detached))
    #expect(store.state.priorityTerminationAlert == nil)
  }

  @Test(.dependencies) func setManualStatusOverridePersists() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.setManualStatusOverride(id: session.id, status: .waitingOnMe)) {
      $0.$sessions.withLock { $0[0].manualStatusOverride = .waitingOnMe }
    }

    await store.send(.setManualStatusOverride(id: session.id, status: nil)) {
      $0.$sessions.withLock { $0[0].manualStatusOverride = nil }
    }
  }

  @Test(.dependencies) func busyTransitionClearsManualOverride() async {
    var session = Self.sampleSession()
    session.manualStatusOverride = .waitingOnMe
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.updateSessionBusyState(id: session.id, terminalID: session.id, busy: true)) {
      $0.$sessions.withLock { sessions in
        sessions[0].updatePrimaryTerminal { $0.lastKnownBusy = true }
        sessions[0].manualStatusOverride = nil
      }
    }
  }

  @Test(.dependencies) func updateSessionBusyStatePersistsTransitionTimestamp() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.updateSessionBusyState(id: session.id, terminalID: session.id, busy: true)) {
      $0.$sessions.withLock { sessions in
        sessions[0].updatePrimaryTerminal { $0.lastKnownBusy = true }
        #expect(sessions[0].lastBusyTransitionAt != nil)
      }
    }

    await store.send(.updateSessionBusyState(id: session.id, terminalID: session.id, busy: false)) {
      $0.$sessions.withLock { sessions in
        sessions[0].updatePrimaryTerminal { $0.lastKnownBusy = false }
        #expect(sessions[0].lastBusyTransitionAt != nil)
      }
    }
  }

  // MARK: - Focus

  @Test(.dependencies) func focusAndUnfocusSession() async {
    let target = UUID()
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }

    await store.send(.focusSession(id: target)) {
      $0.focusedSessionID = target
    }

    await store.send(.focusSession(id: nil)) {
      $0.focusedSessionID = nil
    }
  }

  @Test(.dependencies) func focusForwardRecordsHistoryAndPreviousWalksBack() async {
    // ⌘. forward hops push the outgoing card onto the back-stack; ⌘⇧.
    // (previous) pops it, returning to the exact card you came from —
    // independent of any status/bucket churn that acting on a card causes.
    let a = Self.sampleSession(displayName: "A")
    let b = Self.sampleSession(displayName: "B")
    let c = Self.sampleSession(displayName: "C")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a, b, c] }
    state.focusedSessionID = a.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusForward(to: b.id)) {
      $0.focusHistory = [a.id]
      $0.focusedSessionID = b.id
    }
    await store.send(.focusForward(to: c.id)) {
      $0.focusHistory = [a.id, b.id]
      $0.focusedSessionID = c.id
    }
    await store.send(.focusPreviousInHistory) {
      $0.focusHistory = [a.id]
      $0.focusedSessionID = b.id
    }
    await store.send(.focusPreviousInHistory) {
      $0.focusHistory = []
      $0.focusedSessionID = a.id
    }
    // Trail exhausted → stay put, no mutation.
    await store.send(.focusPreviousInHistory)
  }

  @Test(.dependencies) func focusForwardToNilReturnsToBoardAndClearsHistory() async {
    // Stepping past the last card in a bucket lands on the board (id == nil)
    // and wipes the trail so the next full-screen run starts clean.
    let a = Self.sampleSession(displayName: "A")
    let b = Self.sampleSession(displayName: "B")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a, b] }
    state.focusedSessionID = a.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusForward(to: b.id)) {
      $0.focusHistory = [a.id]
      $0.focusedSessionID = b.id
    }
    await store.send(.focusForward(to: nil)) {
      $0.focusHistory = []
      $0.focusedSessionID = nil
    }
  }

  @Test(.dependencies) func focusPreviousInHistorySkipsMissingSessions() async {
    // A stale trail entry (session no longer visible) is skipped, landing on
    // the most recent card that still exists.
    let a = Self.sampleSession(displayName: "A")
    let c = Self.sampleSession(displayName: "C")
    let ghost = UUID(uuidString: "00000000-0000-0000-0000-0000000000FF")!
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a, c] }
    state.focusedSessionID = c.id
    state.focusHistory = [a.id, ghost]

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusPreviousInHistory) {
      $0.focusHistory = []
      $0.focusedSessionID = a.id
    }
  }

  @Test(.dependencies) func removingSessionPurgesItFromFocusHistory() async {
    let a = Self.sampleSession(displayName: "A")
    let b = Self.sampleSession(displayName: "B")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a, b] }
    state.focusedSessionID = b.id
    state.focusHistory = [a.id]

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
    }
    store.exhaustivity = .off

    await store.send(.requestRemoveSession(id: a.id))
    await store.skipReceivedActions()

    #expect(store.state.focusHistory.isEmpty)
  }

  // MARK: - Repo filter

  @Test(.dependencies) func toggleRepositoryAddsThenRemoves() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }

    await store.send(.toggleRepository(id: "/tmp/repo")) {
      $0.lastLocationByRepositoryFilter[[]] = .board
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/repo"] }
    }

    await store.send(.toggleRepository(id: "/tmp/repo")) {
      $0.lastLocationByRepositoryFilter[["/tmp/repo"]] = .board
      $0.$filters.withLock { $0.selectedRepositoryIDs = [] }
    }
  }

  @Test(.dependencies) func showAllRepositoriesClearsFilter() async {
    let state = BoardFeature.State()
    state.$filters.withLock {
      $0.selectedRepositoryIDs = ["/tmp/a", "/tmp/b"]
    }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.showAllRepositories) {
      $0.lastLocationByRepositoryFilter[["/tmp/a", "/tmp/b"]] = .board
      $0.$filters.withLock { $0.selectedRepositoryIDs = [] }
    }
  }

  @Test(.dependencies) func focusRepositoryReplacesFilterWithSingleRepo() async {
    let state = BoardFeature.State()
    state.$filters.withLock {
      $0.selectedRepositoryIDs = ["/tmp/a", "/tmp/b"]
    }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusRepository(id: "/tmp/c")) {
      $0.lastLocationByRepositoryFilter[["/tmp/a", "/tmp/b"]] = .board
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/c"] }
    }
  }

  @Test(.dependencies) func switchingRepositoryRestoresLastOpenedSession() async {
    // In repo A on session A2, switch to B and open B1, then back to A:
    // A2 is reopened (not A's first card), and back to B reopens B1.
    let a1 = Self.sampleSession(repositoryID: "/tmp/a", displayName: "A1")
    let a2 = Self.sampleSession(repositoryID: "/tmp/a", displayName: "A2")
    let b1 = Self.sampleSession(repositoryID: "/tmp/b", displayName: "B1")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a1, a2, b1] }
    state.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/a"] }
    state.focusedSessionID = a2.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusRepository(id: "/tmp/b")) {
      $0.lastLocationByRepositoryFilter[["/tmp/a"]] = .session(a2.id)
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/b"] }
    }
    await store.send(.focusSession(id: b1.id)) {
      $0.focusedSessionID = b1.id
    }
    await store.send(.focusRepository(id: "/tmp/a")) {
      $0.lastLocationByRepositoryFilter[["/tmp/b"]] = .session(b1.id)
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/a"] }
      $0.focusedSessionID = a2.id
    }
    await store.send(.focusRepository(id: "/tmp/b")) {
      $0.lastLocationByRepositoryFilter[["/tmp/a"]] = .session(a2.id)
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/b"] }
      $0.focusedSessionID = b1.id
    }
  }

  @Test(.dependencies) func switchingRepositoryRestoresBoardWhenLeftOnBoard() async {
    // Left repo A on the board; coming back from a session in B lands on
    // the board, not on a card.
    let a1 = Self.sampleSession(repositoryID: "/tmp/a", displayName: "A1")
    let b1 = Self.sampleSession(repositoryID: "/tmp/b", displayName: "B1")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a1, b1] }
    state.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/a"] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusRepository(id: "/tmp/b")) {
      $0.lastLocationByRepositoryFilter[["/tmp/a"]] = .board
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/b"] }
    }
    await store.send(.focusSession(id: b1.id)) {
      $0.focusedSessionID = b1.id
    }
    await store.send(.focusRepository(id: "/tmp/a")) {
      $0.lastLocationByRepositoryFilter[["/tmp/b"]] = .session(b1.id)
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/a"] }
      $0.focusedSessionID = nil
    }
  }

  @Test(.dependencies) func switchingRepositoryIgnoresRememberedSessionThatIsGone() async {
    // The remembered card was removed: keep the current location so the
    // view's first-card fallback applies.
    let b1 = Self.sampleSession(repositoryID: "/tmp/b", displayName: "B1")
    let ghost = UUID(uuidString: "00000000-0000-0000-0000-0000000000FF")!
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [b1] }
    state.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/b"] }
    state.focusedSessionID = b1.id
    state.lastLocationByRepositoryFilter[["/tmp/a"]] = .session(ghost)

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.focusRepository(id: "/tmp/a")) {
      $0.lastLocationByRepositoryFilter[["/tmp/b"]] = .session(b1.id)
      $0.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/a"] }
    }
  }

  // MARK: - Card search

  @Test(.dependencies) func searchQueryChangedUpdatesState() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }

    await store.send(.searchQueryChanged("auth")) {
      $0.searchQuery = "auth"
    }
    await store.send(.searchQueryChanged("")) {
      $0.searchQuery = ""
    }
  }

  @Test(.dependencies) func visibleSessionsMatchesSearchAcrossNamePromptAndRepo() {
    let auth = Self.sampleSession(repositoryID: "/tmp/centrum", displayName: "Auth flow")
    let tests = Self.sampleSession(repositoryID: "/tmp/supacool", displayName: "Card search")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [auth, tests] }

    state.searchQuery = "AUTH"
    #expect(state.visibleSessions.map(\.id) == [auth.id])

    // Prompt text ("Fix the failing tests") is searchable too.
    state.searchQuery = "failing"
    #expect(state.visibleSessions.map(\.id) == [auth.id, tests.id])

    // Every term must match: repo name + display name narrows to one.
    state.searchQuery = "supacool card"
    #expect(state.visibleSessions.map(\.id) == [tests.id])

    state.searchQuery = "nope"
    #expect(state.visibleSessions.isEmpty)

    state.searchQuery = "   "
    #expect(state.visibleSessions.map(\.id) == [auth.id, tests.id])
  }

  @Test(.dependencies) func searchStacksOnTopOfRepoFilter() {
    let a = Self.sampleSession(repositoryID: "/tmp/a", displayName: "Auth")
    let b = Self.sampleSession(repositoryID: "/tmp/b", displayName: "Auth")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [a, b] }
    state.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/b"] }
    state.searchQuery = "auth"

    #expect(state.visibleSessions.map(\.id) == [b.id])
  }

  // MARK: - Visibility query

  @Test(.dependencies) func visibleSessionsFiltersByRepo() {
    let sessionA = Self.sampleSession(repositoryID: "/tmp/a")
    let sessionB = Self.sampleSession(repositoryID: "/tmp/b")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [sessionA, sessionB] }
    state.$filters.withLock { $0.selectedRepositoryIDs = ["/tmp/a"] }

    #expect(state.visibleSessions.map(\.id) == [sessionA.id])
    #expect(state.filters.includes(repositoryID: "/tmp/a"))
    #expect(!state.filters.includes(repositoryID: "/tmp/b"))
  }

  @Test(.dependencies) func visibleSessionsShowsAllWhenFilterEmpty() {
    let sessionA = Self.sampleSession(repositoryID: "/tmp/a")
    let sessionB = Self.sampleSession(repositoryID: "/tmp/b")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [sessionA, sessionB] }

    #expect(state.visibleSessions.count == 2)
    #expect(state.filters.showsAllRepositories)
  }

  // MARK: - Display name derivation

  @Test func deriveDisplayNameTakesFirstFewWords() {
    let id = UUID()
    let name = AgentSession.deriveDisplayName(
      from: "Fix the broken CI pipeline and add tests",
      fallbackID: id
    )
    #expect(name == "Fix the broken CI pipeline")
  }

  @Test func deriveDisplayNameFallsBackOnEmptyPrompt() {
    let id = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
    let name = AgentSession.deriveDisplayName(from: "", fallbackID: id)
    #expect(name == "Session 12345678")
  }

  @Test func deriveDisplayNameSanitizesPunctuation() {
    let id = UUID()
    let name = AgentSession.deriveDisplayName(
      from: "/c-nightly-regression, please!",
      fallbackID: id
    )
    // Punctuation is a separator; dash and underscore are preserved.
    #expect(name == "c-nightly-regression please")
  }

  @Test func deriveDisplayNameSkipsPathsAndURLs() {
    let id = UUID()
    let droppedFile = AgentSession.deriveDisplayName(
      from: """
        /var/folders/z5/_z25sg/T/TemporaryItems/Screenshot 2026-10-19 at 07.59.51.png

        something with the auto-title doesn't work very well
        """,
      fallbackID: id
    )
    #expect(droppedFile == "something with the auto-title doesn")
    let inline = AgentSession.deriveDisplayName(
      from: "look at ~/Desktop/shot.png and https://example.com/x then fix it",
      fallbackID: id
    )
    #expect(inline == "look at and then fix")
    // A prompt that is nothing but a path keeps the old behavior.
    let onlyPath = AgentSession.deriveDisplayName(from: "/Users/jz/shot.png", fallbackID: id)
    #expect(onlyPath == "Users jz shot png")
  }

  // MARK: - Auto-Observer

  @Test(.dependencies) func toggleAutoObserverFlipsFlag() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      // Enabling fires an immediate autoObserverTriggered so the
      // observer can react to whatever's already on screen. With an
      // empty screen the effect short-circuits to a nil decision.
      $0.terminalClient.readPrimarySurfaceContents = { _, _ in nil }
    }

    await store.send(.toggleAutoObserver(id: session.id)) {
      $0.$sessions.withLock { $0[0].autoObserver = true }
    }
    await store.receive(.autoObserverTriggered(id: session.id)) {
      $0.autoObserverInFlight.insert(session.id)
    }
    await store.receive(._autoObserverDecided(id: session.id, response: nil)) {
      $0.autoObserverInFlight.remove(session.id)
    }
    // Disabling does not fire a trigger.
    await store.send(.toggleAutoObserver(id: session.id)) {
      $0.$sessions.withLock { $0[0].autoObserver = false }
    }
  }

  @Test(.dependencies) func toggleAutoObserverOnRespondsToCurrentScreen() async throws {
    // Mid-session: agent has paused on a permission prompt, user
    // toggles the observer ON. We should immediately read the screen
    // and respond — no need to wait for the next idle/awaiting-input
    // edge.
    let sessionID = UUID()
    let session = Self.sampleSession(id: sessionID)
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.readPrimarySurfaceContents = { _, _ in "Continue? (y/n)" }
      $0.terminalClient.send = { _ in }
      $0.autoObserverClient.decide = { _, _, _ in "y" }
    }

    await store.send(.toggleAutoObserver(id: sessionID)) {
      $0.$sessions.withLock { $0[0].autoObserver = true }
    }
    await store.receive(.autoObserverTriggered(id: sessionID)) {
      $0.autoObserverInFlight.insert(sessionID)
    }
    await store.receive(._autoObserverDecided(id: sessionID, response: "y")) {
      $0.autoObserverInFlight.remove(sessionID)
    }
  }

  @Test(.dependencies) func setAutoObserverPromptPersists() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.setAutoObserverPrompt(id: session.id, prompt: "Allow all file edits")) {
      $0.$sessions.withLock { $0[0].autoObserverPrompt = "Allow all file edits" }
    }
  }

  @Test(.dependencies) func autoObserverTriggeredSkipsWhenDisabled() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    // Session has autoObserver = false (default) → action is a no-op
    await store.send(.autoObserverTriggered(id: session.id))
  }

  @Test(.dependencies) func autoObserverTriggeredReadsScreenAndDecides() async throws {
    let sessionID = UUID()
    let session = Self.sampleSession(id: sessionID)
    var modifiedSession = session
    modifiedSession.autoObserver = true
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [modifiedSession] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.readPrimarySurfaceContents = { _, _ in "Continue? (y/n)" }
      $0.terminalClient.send = { _ in }
      $0.autoObserverClient.decide = { _, _, _ in "y" }
    }

    await store.send(.autoObserverTriggered(id: sessionID)) {
      $0.autoObserverInFlight.insert(sessionID)
    }
    await store.receive(._autoObserverDecided(id: sessionID, response: "y")) {
      $0.autoObserverInFlight.remove(sessionID)
    }
  }

  @Test(.dependencies) func autoObserverSkipsWhenDecisionIsNil() async throws {
    let sessionID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.autoObserver = true
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.readPrimarySurfaceContents = { _, _ in "Some ambiguous output" }
      $0.autoObserverClient.decide = { _, _, _ in nil }
    }

    await store.send(.autoObserverTriggered(id: sessionID)) {
      $0.autoObserverInFlight.insert(sessionID)
    }
    await store.receive(._autoObserverDecided(id: sessionID, response: nil)) {
      $0.autoObserverInFlight.remove(sessionID)
    }
    // No .sendText should be triggered when decision is nil — the test store
    // would fail exhaustiveness if send was called unexpectedly.
  }

  @Test(.dependencies) func autoObserverGuardsAgainstReentrance() async {
    let sessionID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.autoObserver = true
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.autoObserverInFlight.insert(sessionID)

    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    // Already in-flight → second trigger is a no-op.
    await store.send(.autoObserverTriggered(id: sessionID))
  }

  // MARK: - Rerun

  @Test(.dependencies) func convertSessionToWorktreeCreatesWorktreeAndSendsCD() async throws {
    // Confirming the "convert to worktree" popover on the repo-root pill
    // should create a worktree via gitClient and type `cd '<path>'` into
    // the session's focused surface. No surface/process churn — the tab
    // stays alive under its original `worktreeID` state key so hooks and
    // running agents are unaffected. The session's `currentWorkspacePath`
    // flips to the new worktree so the header badge, PR lookup, and
    // subsequent ⌘N all reflect the new workspace immediately.
    let original = Self.sampleSession(repositoryID: "/tmp/repo")
    let repo = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let sentTexts = LockIsolated<[String]>([])
    let createdBranches = LockIsolated<[String]>([])
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [original] }
    state.focusedSessionID = original.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.gitClient.createWorktree = { name, repoRoot, _, _, _, _ in
        createdBranches.withValue { $0.append(name) }
        return Worktree(
          id: "\(repoRoot.path)/worktrees/\(name)",
          name: name,
          detail: "",
          workingDirectory: URL(fileURLWithPath: "\(repoRoot.path)/worktrees/\(name)"),
          repositoryRootURL: repoRoot,
          createdAt: Date(),
          branch: name
        )
      }
      $0.terminalClient.send = { command in
        if case .sendText(_, _, let text) = command {
          sentTexts.withValue { $0.append(text) }
        }
      }
    }
    store.exhaustivity = .off

    await store.send(
      .convertSessionToWorktree(
        id: original.id,
        branchName: "feature/new-flow",
        repositories: [repo]
      )
    )
    await store.finish()

    #expect(createdBranches.value == ["feature/new-flow"])
    #expect(sentTexts.value == ["cd '/tmp/repo/worktrees/feature/new-flow'"])
    // Session is still in the list with the same focus, and the
    // immutable `worktreeID` state key is preserved so existing
    // terminal state lookups continue to resolve. Only the mutable
    // `currentWorkspacePath` field flips to the new worktree path.
    let updated = try #require(store.state.sessions.first(where: { $0.id == original.id }))
    #expect(updated.worktreeID == original.worktreeID)
    #expect(updated.currentWorkspacePath == "/tmp/repo/worktrees/feature/new-flow")
    #expect(store.state.focusedSessionID == original.id)
    #expect(store.state.newTerminalSheet == nil)
  }

  @Test(.dependencies) func openNewTerminalSheetFromSessionDoesNotReuseWorktree() async {
    // New-terminal is always a fresh dialog: even when launched from a
    // session that has been converted from repo root to a worktree, it
    // keeps only the repository preference and starts in the sheet's
    // default scope — a blank worktree — with an empty workspace field.
    let session = AgentSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo", // started at repo root
      currentWorkspacePath: "/tmp/repo/worktrees/feature-x", // converted
      agent: .codex,
      initialPrompt: "Fix tests",
      planMode: true
    )
    let worktree = Worktree(
      id: "/tmp/repo/worktrees/feature-x",
      name: "feature-x",
      detail: "",
      workingDirectory: URL(fileURLWithPath: "/tmp/repo/worktrees/feature-x"),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"),
      createdAt: Date(),
      branch: "feature-x"
    )
    let repo = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: [worktree]
    )
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.focusedSessionID = session.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(
      .openNewTerminalSheetFromSession(id: session.id, repositories: [repo])
    )

    let sheet = store.state.newTerminalSheet
    #expect(sheet?.selectedRepositoryID == "/tmp/repo")
    #expect(sheet?.selectedWorkspace == .newBranch(name: ""))
    #expect(sheet?.workspaceQuery == "")
    #expect(sheet?.prompt == "")
    #expect(sheet?.agent == .claude)
    #expect(sheet?.planMode == false)
  }

  @Test(.dependencies) func repositoriesUpdatedRefreshesOpenNewTerminalSheet() async {
    // Regression: opening the New Terminal sheet during the async repo
    // load window used to freeze the picker on a stale snapshot. The
    // forwarded `_repositoriesUpdated` action must live-patch the open
    // sheet so the user doesn't have to close and reopen.
    let initialRepo = Repository(
      id: "/tmp/alpha",
      rootURL: URL(fileURLWithPath: "/tmp/alpha"),
      name: "alpha",
      worktrees: []
    )
    let addedRepo = Repository(
      id: "/tmp/beta",
      rootURL: URL(fileURLWithPath: "/tmp/beta"),
      name: "beta",
      worktrees: []
    )

    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.openNewTerminalSheet(repositories: [initialRepo]))
    #expect(store.state.newTerminalSheet?.availableRepositories.count == 1)
    #expect(store.state.newTerminalSheet?.selectedRepositoryID == initialRepo.id)

    await store.send(._repositoriesUpdated(repositories: [initialRepo, addedRepo]))
    #expect(store.state.newTerminalSheet?.availableRepositories.count == 2)
    // Selection sticks because the previous repo is still in the list.
    #expect(store.state.newTerminalSheet?.selectedRepositoryID == initialRepo.id)

    // Removing the currently selected repo must heal the selection to a
    // still-valid one rather than leaving a dangling id.
    await store.send(._repositoriesUpdated(repositories: [addedRepo]))
    #expect(store.state.newTerminalSheet?.availableRepositories.count == 1)
    #expect(store.state.newTerminalSheet?.selectedRepositoryID == addedRepo.id)
  }

  @Test(.dependencies) func repositoriesUpdatedIsNoOpWhenSheetClosed() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }
    store.exhaustivity = .off

    let repo = Repository(
      id: "/tmp/alpha",
      rootURL: URL(fileURLWithPath: "/tmp/alpha"),
      name: "alpha",
      worktrees: []
    )
    await store.send(._repositoriesUpdated(repositories: [repo]))
    #expect(store.state.newTerminalSheet == nil)
  }

  @Test(.dependencies) func convertSessionToWorktreeIgnoresEmptyBranchName() async {
    let original = Self.sampleSession(repositoryID: "/tmp/repo")
    let repo = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [original] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    // Whitespace-only branch name is a no-op — no effect runs, so no
    // gitClient / terminalClient overrides are required.
    await store.send(
      .convertSessionToWorktree(
        id: original.id,
        branchName: "   ",
        repositories: [repo]
      )
    )
    await store.finish()
  }

  @Test(.dependencies) func rerunDetachedSessionKeepsOriginalUntilCancel() async {
    // Clicking Rerun should NOT remove the original card from state —
    // otherwise a failed/cancelled sheet would lose the session and its
    // prompt. The original stays put until a new session is created
    // (`.created` delegate) or the sheet is cancelled.
    let session = Self.sampleSession()
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.focusedSessionID = session.id

    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.rerunDetachedSession(id: session.id, repositories: [])) {
      $0.focusedSessionID = nil
      $0.pendingRerunSessionID = session.id
      // Sessions list is intentionally untouched.
    }
    #expect(store.state.sessions.contains(where: { $0.id == session.id }))

    await store.send(.newTerminalSheet(.presented(.delegate(.cancel)))) {
      $0.newTerminalSheet = nil
      $0.pendingRerunSessionID = nil
    }
    // Original session survives a cancelled rerun.
    #expect(store.state.sessions.contains(where: { $0.id == session.id }))
  }

  @Test(.dependencies) func rerunDetachedSessionDropsOriginalOnCreate() async {
    let original = Self.sampleSession(displayName: "Original")
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [original] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      // createSession kicks off background inference; stub it out.
      struct NoInference: Error {}
      $0.backgroundInferenceClient.infer = { _, _ in throw NoInference() }
    }
    store.exhaustivity = .off

    await store.send(.rerunDetachedSession(id: original.id, repositories: [])) {
      $0.pendingRerunSessionID = original.id
    }
    let replacement = Self.sampleSession(displayName: "Replacement")
    await store.send(.newTerminalSheet(.presented(.delegate(.created(replacement)))))
    await store.receive(.createSession(replacement))
    // Original is gone, replacement is in.
    #expect(!store.state.sessions.contains(where: { $0.id == original.id }))
    #expect(store.state.sessions.contains(where: { $0.id == replacement.id }))
    #expect(store.state.pendingRerunSessionID == nil)
  }

  @Test(.dependencies) func restoreShellSessionLayoutSendsTerminalRestoreCommand() async throws {
    let sessionID = UUID()
    let now = Date(timeIntervalSince1970: 1_750_000_123)
    let session = AgentSession(
      id: sessionID,
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo",
      currentWorkspacePath: "/tmp/repo/packages/api",
      agent: nil,
      initialPrompt: "",
      lastKnownBusy: true,
      parked: true
    )
    let repo = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "Repo",
      worktrees: []
    )
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.date = .constant(now)
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.restoreShellSessionLayout(id: sessionID, repositories: [repo])) {
      $0.$sessions.withLock { sessions in
        sessions[0].parked = false
        sessions[0].updatePrimaryTerminal {
          $0.lastKnownBusy = false
          $0.lastBusyTransitionAt = nil
          $0.lastActivityAt = now
        }
      }
      $0.reinitializingSessionIDs = [sessionID]
      $0.focusedSessionID = sessionID
    }
    await store.finish()

    let command = try #require(sentCommands.value.first)
    guard case .restoreShellLayout(let worktree, let tabID) = command else {
      Issue.record("Expected restoreShellLayout command, got \(command)")
      return
    }
    #expect(tabID.rawValue == sessionID)
    #expect(worktree.id == "/tmp/repo")
    #expect(worktree.workingDirectory.path(percentEncoded: false) == "/tmp/repo/packages/api")
  }

  @Test(.dependencies) func resumeDetachedSessionMarksReinitializingUntilTabExists() async throws {
    let sessionID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.updatePrimaryTerminal {
      $0.agentNativeSessionID = "native-session-123"
      $0.lastKnownBusy = true
    }
    session.parked = true
    let repo = Repository(
      id: session.repositoryID,
      rootURL: URL(fileURLWithPath: session.repositoryID),
      name: "Repo",
      worktrees: []
    )
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSession(id: sessionID, repositories: [repo]))

    #expect(store.state.reinitializingSessionIDs == [sessionID])
    #expect(store.state.sessions.first?.parked == false)
    #expect(store.state.sessions.first?.lastKnownBusy == false)
    #expect(store.state.focusedSessionID == sessionID)

    let command = try #require(sentCommands.value.first)
    guard case .createTabWithInput(let worktree, let input, let runSetupScriptIfNew, let id) = command else {
      Issue.record("Expected createTabWithInput command, got \(command)")
      return
    }
    #expect(worktree.id == session.worktreeID)
    #expect(input.contains("native-session-123"))
    #expect(runSetupScriptIfNew == false)
    #expect(id == sessionID)

    await store.send(.sessionTabPresenceObserved(id: sessionID, exists: true)) {
      $0.reinitializingSessionIDs = []
    }
    await store.finish()
  }

  @Test(.dependencies) func resumePickerMarksReinitializingUntilTabExists() async throws {
    let sessionID = UUID()
    var session = Self.sampleSession(id: sessionID)
    session.updatePrimaryTerminal { $0.agentNativeSessionID = nil }
    let repo = Repository(
      id: session.repositoryID,
      rootURL: URL(fileURLWithPath: session.repositoryID),
      name: "Repo",
      worktrees: []
    )
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.resumeDetachedSessionWithPicker(id: sessionID, repositories: [repo]))

    #expect(store.state.reinitializingSessionIDs == [sessionID])
    #expect(store.state.focusedSessionID == sessionID)
    let command = try #require(sentCommands.value.first)
    guard case .createTabWithInput(_, let input, let runSetupScriptIfNew, let id) = command else {
      Issue.record("Expected createTabWithInput picker command, got \(command)")
      return
    }
    #expect(input.contains("--resume"))
    #expect(runSetupScriptIfNew == false)
    #expect(id == sessionID)

    await store.send(.sessionTabPresenceObserved(id: sessionID, exists: true)) {
      $0.reinitializingSessionIDs = []
    }
    await store.finish()
  }

  @Test(.dependencies) func reconnectRemoteSessionMarksReinitializingUntilTabExists() async throws {
    let sessionID = UUID()
    let hostID = UUID()
    let workspaceID = UUID()
    var session = Self.sampleSession(
      id: sessionID,
      repositoryID: "/tmp/repo",
      worktreeID: "remote://prod/app"
    )
    session.remoteWorkspaceID = workspaceID
    session.remoteHostID = hostID
    session.tmuxSessionName = "supacool-\(sessionID.uuidString.lowercased())"
    session.remoteConnectionLost = true
    let host = RemoteHost(
      id: hostID,
      sshAlias: "prod",
      connection: .init(user: "deploy", hostname: "prod.example.com"),
      deferToSSHConfig: false
    )
    let workspace = RemoteWorkspace(
      id: workspaceID,
      hostID: hostID,
      remoteWorkingDirectory: "/srv/app"
    )
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.$remoteHosts.withLock { $0 = [host] }
    state.$remoteWorkspaces.withLock { $0 = [workspace] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.hookSocketPath = { "/tmp/supacool.sock" }
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.reconnectRemoteSession(id: sessionID))

    #expect(store.state.reinitializingSessionIDs == [sessionID])
    #expect(store.state.sessions.first?.remoteConnectionLost == false)

    let commands = sentCommands.value
    #expect(commands.count == 2)
    guard case .destroyTab(let destroyedWorktree, let destroyedTabID) = try #require(commands.first) else {
      Issue.record("Expected destroyTab command, got \(String(describing: commands.first))")
      return
    }
    #expect(destroyedWorktree.id == session.worktreeID)
    #expect(destroyedTabID.rawValue == sessionID)

    guard
      case .createRemoteTab(let worktree, let command, let id, let surfaceID) = try #require(commands.last)
    else {
      Issue.record("Expected createRemoteTab command, got \(String(describing: commands.last))")
      return
    }
    #expect(worktree.id == session.worktreeID)
    #expect(!command.isEmpty)
    #expect(id == sessionID)
    #expect(surfaceID == sessionID)

    await store.send(.sessionTabPresenceObserved(id: sessionID, exists: true)) {
      $0.reinitializingSessionIDs = []
    }
    await store.finish()
  }

  @Test(.dependencies) func restoreShellSessionLayoutIgnoresAgentSessions() async {
    let session = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.restoreShellSessionLayout(id: session.id, repositories: []))
    await store.receive(.resumeFailed(id: session.id, message: "Only local shell sessions can restore a shell layout."))
    await store.finish()

    #expect(sentCommands.value.isEmpty)
  }

  // MARK: - Worktree prune

  @Test(.dependencies) func pruneWorktreesHappyPath() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    } withDependencies: {
      $0.supacoolWorktreePrune.prune = { _ in
        SupacoolPruneResult(prunedRefs: ["foo", "bar"], rawOutput: "")
      }
    }
    store.exhaustivity = .off

    await store.send(
      .pruneWorktreesRequested(repositoryID: "/tmp/repo", repositoryName: "repo")
    )
    await store.receive(\._pruneWorktreesResult)

    guard let alert = store.state.pruneAlert,
      case .success(let prunedCount, let orphanSessionIDs) = alert.outcome
    else {
      Issue.record("Expected success outcome, got \(String(describing: store.state.pruneAlert))")
      return
    }
    #expect(prunedCount == 2)
    #expect(orphanSessionIDs.isEmpty)
    #expect(alert.repositoryName == "repo")
  }

  @Test(.dependencies) func pruneWorktreesFindsOrphanSessions() async {
    // A session whose worktreeID path doesn't exist → orphan.
    let ghost = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/does-not-exist-\(UUID().uuidString)"
    )
    // A session running at repo root (worktreeID == repositoryID) must
    // NOT be flagged as an orphan even if /tmp/repo itself doesn't
    // exist, per the helper's contract.
    let rootSession = Self.sampleSession(
      repositoryID: "/tmp/repo",
      worktreeID: "/tmp/repo"
    )
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [ghost, rootSession] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.supacoolWorktreePrune.prune = { _ in
        SupacoolPruneResult(prunedRefs: ["gone"], rawOutput: "")
      }
    }
    store.exhaustivity = .off

    await store.send(
      .pruneWorktreesRequested(repositoryID: "/tmp/repo", repositoryName: "repo")
    )
    await store.receive(\._pruneWorktreesResult)

    guard let alert = store.state.pruneAlert,
      case .success(let prunedCount, let orphanSessionIDs) = alert.outcome
    else {
      Issue.record("Expected success outcome")
      return
    }
    #expect(prunedCount == 1)
    #expect(orphanSessionIDs == [ghost.id])
  }

  @Test(.dependencies) func pruneWorktreesConfirmOrphanRemovalDispatchesRemoveSession() async {
    let orphanA = Self.sampleSession()
    let orphanB = Self.sampleSession()
    let state = BoardFeature.State()
    state.$sessions.withLock { $0 = [orphanA, orphanB] }

    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      // .removeSession now reads `\.date` to stamp the trash entry.
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
    }
    store.exhaustivity = .off

    await store.send(.confirmPruneOrphans(sessionIDs: [orphanA.id, orphanB.id]))

    // Both removals should flow through the existing .removeSession path.
    await store.receive(.removeSession(id: orphanA.id))
    await store.receive(.removeSession(id: orphanB.id))
    #expect(store.state.sessions.isEmpty)
  }

  @Test(.dependencies) func pruneWorktreesNothingToClean() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    } withDependencies: {
      $0.supacoolWorktreePrune.prune = { _ in
        SupacoolPruneResult(prunedRefs: [], rawOutput: "")
      }
    }
    store.exhaustivity = .off

    await store.send(
      .pruneWorktreesRequested(repositoryID: "/tmp/repo", repositoryName: "repo")
    )
    await store.receive(\._pruneWorktreesResult)

    guard let alert = store.state.pruneAlert,
      case .success(let prunedCount, let orphanSessionIDs) = alert.outcome
    else {
      Issue.record("Expected success outcome")
      return
    }
    #expect(prunedCount == 0)
    #expect(orphanSessionIDs.isEmpty)
  }

  @Test(.dependencies) func pruneWorktreesFailureShowsError() async {
    struct PruneExploded: LocalizedError {
      var errorDescription: String? { "git exploded" }
    }
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    } withDependencies: {
      $0.supacoolWorktreePrune.prune = { _ in throw PruneExploded() }
    }
    store.exhaustivity = .off

    await store.send(
      .pruneWorktreesRequested(repositoryID: "/tmp/repo", repositoryName: "repo")
    )
    await store.receive(\._pruneWorktreesResult)

    guard let alert = store.state.pruneAlert,
      case .failure(let message) = alert.outcome
    else {
      Issue.record("Expected failure outcome")
      return
    }
    #expect(message == "git exploded")
  }

  @Test func parsePrunedRefsExtractsRemovedNames() {
    let sample = """
      Removing worktrees/foo: gitdir file points to non-existent location
      Removing worktrees/bar-baz: some reason
      unrelated chatter line
      """
    #expect(parsePrunedRefs(from: sample) == ["foo", "bar-baz"])
  }

  @Test func parsePrunedRefsReturnsEmptyOnCleanOutput() {
    #expect(parsePrunedRefs(from: "") == [])
    #expect(parsePrunedRefs(from: "nothing pruned") == [])
  }

  // MARK: - Tray cards

  @Test(.dependencies) func trayCardPushedAppendsCard() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }
    let card = TrayCard(kind: .staleHooks(slots: [.claudeProgress]))
    await store.send(.trayCardPushed(card)) {
      $0.trayCards = [card]
    }
  }

  @Test(.dependencies) func trayCardPushedDedupesByKind() async {
    // A second push with an identical kind — even if the id differs —
    // should be dropped so repeated launches don't stack duplicates.
    var state = BoardFeature.State()
    let existing = TrayCard(kind: .staleHooks(slots: [.claudeProgress]))
    state.trayCards = [existing]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    let duplicate = TrayCard(kind: .staleHooks(slots: [.claudeProgress]))
    await store.send(.trayCardPushed(duplicate))
    // No state change expected; exhaustive store would fail if one occurred.
  }

  @Test(.dependencies) func trayCardDismissedRemovesCard() async {
    var state = BoardFeature.State()
    let card = TrayCard(kind: .staleHooks(slots: [.claudeProgress]))
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    await store.send(.trayCardDismissed(id: card.id)) {
      $0.trayCards = []
    }
  }

  @Test(.dependencies) func trayCardPrimaryTappedStaleHooksRoutesToSettings() async {
    var state = BoardFeature.State()
    let card = TrayCard(kind: .staleHooks(slots: [.codexNotifications]))
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    await store.send(.trayCardPrimaryTapped(id: card.id)) {
      $0.trayCards = []
    }
    await store.receive(\.delegate.openSettingsRequested)
  }

  @Test(.dependencies) func sessionSpawnProgressUpdatesOnlyTheStartingCard() async {
    // Worktree-creation output lands on the "Starting session" card so a
    // long hook wait shows its cause; other card kinds ignore it.
    let sessionID = UUID()
    let starting = TrayCard(
      id: sessionID,
      kind: .sessionCreating(sessionID: sessionID, displayName: "Fix main")
    )
    let failed = TrayCard(kind: .sessionSpawnFailed(displayName: "Old", message: "boom", draftSnapshot: nil))
    var state = BoardFeature.State()
    state.trayCards = [starting, failed]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(._sessionSpawnProgress(sessionID: sessionID, line: "devlock: waiting (30s)…")) {
      $0.trayCards[id: sessionID]?.progress = "devlock: waiting (30s)…"
    }
    await store.send(._sessionSpawnProgress(sessionID: failed.id, line: "ignored"))
  }

  @Test(.dependencies) func updateSessionBusyTrueClearsSessionCreatingCard() async {
    // The "Starting session" card auto-dismisses on the session's first
    // busy=true transition — that's the signal the PTY is live and the
    // agent is actually running.
    let session = Self.sampleSession(displayName: "Starting soon")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.trayCards = [Self.sessionCreatingCard(for: session)]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    // Timestamps are injected via non-deterministic `Date()` in the
    // reducer — exhaustive equality would flake, so we check tray
    // clearance separately.
    store.exhaustivity = .off

    await store.send(.updateSessionBusyState(id: session.id, terminalID: session.id, busy: true))
    #expect(store.state.trayCards.isEmpty)
  }

  @Test(.dependencies) func updateSessionBusyFalseKeepsSessionCreatingCard() async {
    // A busy=false transition alone must NOT clear the progress
    // indicator. Status observation is the separate fallback path.
    let session = Self.sampleSession(displayName: "Starting soon")
    var state = BoardFeature.State()
    state.$sessions.withLock {
      $0 = [session]
      $0[0].updatePrimaryTerminal { $0.lastKnownBusy = true }
    }
    let card = Self.sessionCreatingCard(for: session)
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    store.exhaustivity = .off

    await store.send(.updateSessionBusyState(id: session.id, terminalID: session.id, busy: false))
    #expect(store.state.trayCards == [card])
  }

  @Test(.dependencies) func sessionStatusObservedFreshClearsSessionCreatingCard() async {
    let session = Self.sampleSession(displayName: "Starting soon")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.trayCards = [Self.sessionCreatingCard(for: session)]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.sessionStatusObserved(id: session.id, status: .fresh)) {
      $0.trayCards = []
    }
  }

  @Test(.dependencies) func sessionStatusObservedDetachedKeepsSessionCreatingCard() async {
    let session = Self.sampleSession(displayName: "Starting soon")
    let card = Self.sessionCreatingCard(for: session)
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.sessionStatusObserved(id: session.id, status: .detached))
    #expect(store.state.trayCards == [card])
  }

  @Test(.dependencies) func trayCardPrimaryTappedSessionCreatingFocusesSession() async {
    let session = Self.sampleSession(displayName: "Deploy")
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    let card = Self.sessionCreatingCard(for: session)
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayCardPrimaryTapped(id: card.id)) {
      $0.trayCards = []
    }
    await store.receive(.focusSession(id: session.id)) {
      $0.focusedSessionID = session.id
    }
  }

  @Test(.dependencies) func removeSessionClearsLingeringSessionCreatingCard() async {
    // If the user trashes a card before the first busy transition fires
    // (e.g. a fast-fail spawn), the creating-card should go too.
    let session = Self.sampleSession()
    var state = BoardFeature.State()
    state.$sessions.withLock { $0 = [session] }
    state.$trashedSessions.withLock { $0 = [] }
    state.trayCards = [Self.sessionCreatingCard(for: session)]
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      // .removeSession reads `\.date` to stamp the trash entry.
      $0.date = .constant(Date(timeIntervalSince1970: 1_750_000_000))
    }
    // Reducer writes to $trashedSessions; this test only cares about
    // tray-card cleanup, so the rest of the state is non-exhaustive.
    store.exhaustivity = .off

    await store.send(.removeSession(id: session.id)) {
      $0.trayCards = []
    }
    await store.receive(\.delegate.sessionRemoved)
  }

  @Test(.dependencies) func trayCardSecondaryTappedStaleHooksRequestsReinstall() async {
    // Optimistic: the card clears immediately on Reinstall tap, the
    // delegate carries the slots forward for AppFeature to fan out.
    let card = TrayCard(
      kind: .staleHooks(slots: [.claudeProgress, .codexNotifications])
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayCardSecondaryTapped(id: card.id)) {
      $0.trayCards = []
    }
    await store.receive(\.delegate.reinstallHooksRequested)
  }

  @Test(.dependencies) func trayNoteHookInstalledNarrowsStaleCard() async {
    // A per-slot success narrows a multi-slot stale card rather than
    // removing it outright — the remaining drift still needs fixing.
    let card = TrayCard(
      kind: .staleHooks(slots: [.claudeProgress, .codexNotifications])
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayNoteHookInstalled(slot: .claudeProgress)) {
      $0.trayCards[id: card.id]?.kind = .staleHooks(slots: [.codexNotifications])
    }
  }

  @Test(.dependencies) func trayNoteHookInstalledRemovesCardWhenEmpty() async {
    let card = TrayCard(kind: .staleHooks(slots: [.codexProgress]))
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayNoteHookInstalled(slot: .codexProgress)) {
      $0.trayCards = []
    }
  }

  @Test(.dependencies) func trayNoteHookInstalledClearsMatchingFailureCard() async {
    // A retry success should dismiss a stale failure card for the same
    // slot — the user shouldn't have to × a resolved error.
    let failureCard = TrayCard(
      kind: .hookInstallFailed(slot: .claudeNotifications, message: "boom")
    )
    var state = BoardFeature.State()
    state.trayCards = [failureCard]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayNoteHookInstalled(slot: .claudeNotifications)) {
      $0.trayCards = []
    }
  }

  @Test(.dependencies) func trayCardPrimaryTappedHookInstallFailedOpensSettings() async {
    let card = TrayCard(
      kind: .hookInstallFailed(slot: .claudeProgress, message: "permission denied")
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayCardPrimaryTapped(id: card.id)) {
      $0.trayCards = []
    }
    await store.receive(\.delegate.openSettingsRequested)
  }

  @Test(.dependencies) func trayCardPrimaryTappedWorktreeDeleteFailedJustDismisses() async {
    let card = TrayCard(
      kind: .worktreeDeleteFailed(path: "/tmp/repo/feat-x", message: "permission denied")
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayCardPrimaryTapped(id: card.id)) {
      $0.trayCards = []
    }
  }

  /// Tapping a `.sessionSpawnFailed` card that carries a draft snapshot
  /// reopens the New Terminal sheet with the user's submitted values
  /// pre-filled. This is the recovery affordance for a failed
  /// submission — same path the draft pill uses, just triggered from
  /// the failure card instead.
  @Test(.dependencies) func trayCardPrimaryTappedSessionSpawnFailedWithDraftReopensSheet() async {
    let repo = Repository(
      id: "/tmp/repo",
      rootURL: URL(fileURLWithPath: "/tmp/repo"),
      name: "test-repo",
      worktrees: []
    )
    let snapshot = Draft(
      id: UUID(),
      repositoryID: "/tmp/repo",
      prompt: "Retry me",
      agent: .claude,
      workspaceQuery: "feat-retry",
      planMode: false
    )
    let card = TrayCard(
      kind: .sessionSpawnFailed(
        displayName: "Retry me",
        message: "Git command failed",
        draftSnapshot: snapshot
      )
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    // Sheet state carries non-trivial internal computed fields (branch
    // lists, PR lookup, etc.) so we can't assert the entire shape
    // exhaustively — just confirm the sheet appears with the snapshot
    // values restored.
    store.exhaustivity = .off

    await store.send(.trayCardPrimaryTapped(id: card.id, repositories: [repo]))
    #expect(store.state.trayCards.isEmpty)
    #expect(store.state.newTerminalSheet?.prompt == "Retry me")
    #expect(store.state.newTerminalSheet?.agent == .claude)
    #expect(store.state.newTerminalSheet?.workspaceQuery == "feat-retry")
    #expect(store.state.newTerminalSheet?.selectedRepositoryID == "/tmp/repo")
  }

  /// Copy button puts "title\nmessage" on the pasteboard for any error
  /// card. Card stays visible — copying is non-destructive so the user
  /// can still Debug or × after pasting.
  @Test(.dependencies) func trayCardCopyTappedPutsTitleAndMessageOnPasteboard() async {
    let card = TrayCard(
      kind: .sessionSpawnFailed(
        displayName: "Retry me",
        message: "Git command failed: permission denied",
        draftSnapshot: nil
      )
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()

    await store.send(.trayCardCopyTapped(id: card.id))
    #expect(store.state.trayCards.count == 1)  // card stays
    #expect(pasteboard.string(forType: .string) == "Couldn't start Retry me\nGit command failed: permission denied")
  }

  /// Copy is a no-op on non-error cards (no `errorContent`). Nothing
  /// on the pasteboard, card stays put.
  @Test(.dependencies) func trayCardCopyTappedStaleHooksIsNoOp() async {
    let card = TrayCard(kind: .staleHooks(slots: [.claudeProgress]))
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString("sentinel", forType: .string)

    await store.send(.trayCardCopyTapped(id: card.id))
    #expect(store.state.trayCards.count == 1)
    #expect(pasteboard.string(forType: .string) == "sentinel")
  }

  /// Debug button opens the debug sheet with a `.spawnFailure` source
  /// seeded from the card's title + message, and removes the card.
  /// Skipped if no registered repo holds `supacool.xcodeproj` — but
  /// we can't easily fabricate one in tests, so this test asserts the
  /// no-supacool-repo branch is a no-op and a second test would need a
  /// real filesystem fixture for the happy path. Here we cover the
  /// guard path.
  @Test(.dependencies) func trayCardDebugTappedWithoutSupacoolRepoIsNoOp() async {
    let card = TrayCard(
      kind: .hookInstallFailed(slot: .claudeProgress, message: "boom")
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }
    let unrelatedRepo = Repository(
      id: "/tmp/not-supacool",
      rootURL: URL(fileURLWithPath: "/tmp/not-supacool"),
      name: "not-supacool",
      worktrees: []
    )

    await store.send(.trayCardDebugTapped(id: card.id, repositories: [unrelatedRepo]))
    #expect(store.state.trayCards.count == 1)
    #expect(store.state.debugSheet == nil)
  }

  /// A `.sessionSpawnFailed` card without a snapshot (e.g. a conflict-
  /// recovery retry that failed past the sheet) should just dismiss
  /// on tap rather than opening an empty New Terminal sheet.
  @Test(.dependencies) func trayCardPrimaryTappedSessionSpawnFailedNoSnapshotDismisses() async {
    let card = TrayCard(
      kind: .sessionSpawnFailed(
        displayName: "Past-the-sheet failure",
        message: "boom",
        draftSnapshot: nil
      )
    )
    var state = BoardFeature.State()
    state.trayCards = [card]
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.trayCardPrimaryTapped(id: card.id)) {
      $0.trayCards = []
    }
    #expect(store.state.newTerminalSheet == nil)
  }

  // MARK: - Worktree-conflict alert

  @Test(.dependencies) func sessionSpawnConflictPresentsAlertAndKeepsPlaceholder() async {
    let sessionID = UUID()
    let displayName = "Continue work"
    let alertID = UUID(uuidString: "AAAAAAAA-1234-1234-1234-AAAAAAAAAAAA")!
    let placeholder = TrayCard(
      id: sessionID,
      kind: .sessionCreating(sessionID: sessionID, displayName: displayName)
    )
    let request = Self.sampleSpawnRequest(sessionID: sessionID)
    let existing = Self.sampleConflictingWorktree(branch: "feat/x")
    var state = BoardFeature.State()
    state.trayCards = [placeholder]
    let store = TestStore(initialState: state) {
      BoardFeature()
    } withDependencies: {
      $0.uuid = .constant(alertID)
    }

    await store.send(
      ._sessionSpawnConflict(
        sessionID: sessionID,
        placeholderDisplayName: displayName,
        request: request,
        branch: "feat/x",
        existing: existing
      )
    ) {
      $0.worktreeConflictAlert = BoardFeature.WorktreeConflictAlertState(
        id: alertID,
        sessionID: sessionID,
        placeholderDisplayName: displayName,
        request: request,
        branch: "feat/x",
        existingWorktree: existing
      )
    }
    // Placeholder stays — user gets a visual anchor while they pick.
    #expect(store.state.trayCards.contains(where: { $0.id == sessionID }))
  }

  @Test(.dependencies) func dismissWorktreeConflictAlertClearsAlertAndDropsPlaceholder() async {
    let sessionID = UUID()
    let displayName = "Continue work"
    let placeholder = TrayCard(
      id: sessionID,
      kind: .sessionCreating(sessionID: sessionID, displayName: displayName)
    )
    let request = Self.sampleSpawnRequest(sessionID: sessionID)
    let alert = BoardFeature.WorktreeConflictAlertState(
      sessionID: sessionID,
      placeholderDisplayName: displayName,
      request: request,
      branch: "feat/x",
      existingWorktree: Self.sampleConflictingWorktree(branch: "feat/x")
    )
    var state = BoardFeature.State()
    state.trayCards = [placeholder]
    state.worktreeConflictAlert = alert
    let store = TestStore(initialState: state) {
      BoardFeature()
    }

    await store.send(.dismissWorktreeConflictAlert) {
      $0.worktreeConflictAlert = nil
      $0.trayCards = []
    }
  }

  @Test(.dependencies)
  func dismissWorktreeConflictAlertWithNoAlertIsNoOp() async {
    let store = TestStore(initialState: BoardFeature.State()) {
      BoardFeature()
    }
    await store.send(.dismissWorktreeConflictAlert)
  }

  // MARK: - Helpers

  private struct LifecycleCall: Equatable, Sendable {
    let kind: ServerLifecycleScriptKind
    let script: String
    let context: ServerLifecycleScriptContext
  }

  /// Fixed clock for the server-lifecycle tests so the status throttle's
  /// `serverLifecycleLastCheckedAt` stamp is assertable.
  private static let lifecycleTestDate = Date(timeIntervalSince1970: 1_700_000_000)

  private static func sessionCreatingCard(for session: AgentSession) -> TrayCard {
    TrayCard(
      id: session.id,
      kind: .sessionCreating(sessionID: session.id, displayName: session.displayName)
    )
  }

  private static func configureServerLifecycle(
    repositoryID: String,
    name: String = "Dev server",
    statusScript: String = "",
    startScript: String = "",
    stopScript: String = "",
    autoStopOnSessionRemove: Bool = true,
    autoStopOnPark: Bool = true,
    autoStartOnUnpark: Bool = false
  ) {
    @Shared(.repositorySettings(URL(fileURLWithPath: repositoryID))) var settings: RepositorySettings
    $settings.withLock {
      $0 = .default
      $0.serverLifecycle = ServerLifecycleSettings(
        name: name,
        statusScript: statusScript,
        startScript: startScript,
        stopScript: stopScript,
        autoStopOnSessionRemove: autoStopOnSessionRemove,
        autoStopOnPark: autoStopOnPark,
        autoStartOnUnpark: autoStartOnUnpark
      )
    }
  }

  private static func lifecycleContext(
    for session: AgentSession,
    event: String
  ) -> ServerLifecycleScriptContext {
    ServerLifecycleScriptContext(
      event: event,
      sessionID: session.id.uuidString.lowercased(),
      sessionName: session.displayName
    )
  }

  private static func sampleSession(
    id: UUID = UUID(),
    repositoryID: String = "/tmp/repo",
    worktreeID: String? = nil,
    displayName: String? = nil,
    removeBackingWorktreeOnDelete: Bool = false,
    isPriority: Bool = false
  ) -> AgentSession {
    AgentSession(
      id: id,
      repositoryID: repositoryID,
      worktreeID: worktreeID ?? repositoryID,
      agent: .claude,
      initialPrompt: "Fix the failing tests",
      displayName: displayName,
      removeBackingWorktreeOnDelete: removeBackingWorktreeOnDelete,
      isPriority: isPriority
    )
  }

  private static func sampleSpawnRequest(
    sessionID: UUID,
    branch: String = "feat/x"
  ) -> SessionSpawner.LocalRequest {
    SessionSpawner.LocalRequest(
      sessionID: sessionID,
      repository: Repository(
        id: "/tmp/repo",
        rootURL: URL(fileURLWithPath: "/tmp/repo"),
        name: "test-repo",
        worktrees: []
      ),
      selection: .existingBranch(name: branch),
      agent: .claude,
      prompt: "Continue work",
      planMode: false,
      remoteControl: false,
      remoteControlName: nil,
      model: nil,
      bypassPermissions: true,
      fetchOriginBeforeCreation: false,
      rerunOwnedWorktreeID: nil,
      pullRequestLookup: .idle,
      suggestedDisplayName: nil,
      removeBackingWorktreeOnDelete: true
    )
  }

  private static func sampleConflictingWorktree(
    branch: String,
    repoRoot: URL = URL(fileURLWithPath: "/tmp/repo")
  ) -> Worktree {
    let url = URL(fileURLWithPath: "/tmp/conflict/elsewhere/\(branch)").standardizedFileURL
    return Worktree(
      id: url.path(percentEncoded: false),
      name: branch,
      detail: "",
      workingDirectory: url,
      repositoryRootURL: repoRoot,
      branch: branch
    )
  }
}
