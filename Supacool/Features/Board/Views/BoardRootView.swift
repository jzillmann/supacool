import AppKit
import ComposableArchitecture
import SwiftUI

/// Top-level Matrix Board container. Swaps between the board grid and a
/// full-screen terminal view based on `focusedSessionID`. Since Phase 4f
/// this is the primary root view of the app.
///
/// `onAddRepository` is a callback up to the parent (ContentView) which
/// owns the file importer — the board itself doesn't know how to trigger
/// the macOS open panel.
struct BoardRootView: View {
  @Bindable var store: StoreOf<BoardFeature>
  let repositories: IdentifiedArrayOf<Repository>
  let worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry]
  let terminalManager: WorktreeTerminalManager
  let shortcutOverrides: [AppShortcutID: AppShortcutOverride]
  let onAddRepository: () -> Void
  let onConfigureRepositories: () -> Void

  /// The session being renamed right now (nil = alert hidden). Owned here so
  /// both the board cards and the full-screen header can trigger rename
  /// through a single code path.
  @State private var renamingSessionID: AgentSession.ID?
  @State private var renameDraft: String = ""

  /// Keyboard-nav highlight lives here (not on `BoardView`) because
  /// `BoardView` is torn down and re-created every time the user enters
  /// and exits a full-screen session — @State on BoardView would reset
  /// to the first card on re-entry. Keeping it on BoardRootView preserves
  /// "come back to the card you just left."
  @State private var highlightedSessionID: AgentSession.ID?

  /// Multi-select is transient board UI state. Shift-click (or ⌘-click)
  /// toggles cards so context-menu actions can run across the selection.
  @State private var selectedSessionIDs: Set<AgentSession.ID> = []

  /// When true, the ⌘-Tab-style session switcher overlay is visible over
  /// the full-screen terminal. Opened by `⌘⌥←/→/↑/↓` (plain ⌘+arrow is
  /// reserved for the terminal surface's own line-navigation), committed
  /// on ⌥ release (see `SessionSwitcherOverlay`).
  @State private var isSessionSwitcherPresented: Bool = false

  /// Auto-zoom back to the board the moment a submitted prompt kicks the
  /// agent from idle → busy, so the user can see the whole fleet at a
  /// glance while the agent works. Gated on
  /// `session.hasCompletedAtLeastOnce` so a session's *initial* launch
  /// doesn't bounce out.
  @AppStorage("supacool.autoZoomBackOnPrompt") private var autoZoomBackOnPrompt: Bool = true

  /// Board bucket layout: carousel rails (default) vs full matrix grid.
  /// Read by BoardView via the same UserDefaults key; toggled from the
  /// toolbar button below or ⇧⌘M.
  @AppStorage("supacool.boardMatrixLayout") private var matrixLayoutEnabled: Bool = true

  /// Pending auto-navigate triggered by an idle→busy transition. `destination`
  /// nil = back to board; otherwise the session to focus next. The view
  /// shows a countdown banner and commits the nav when the task completes;
  /// Esc, a fast agent reply, or any manual focus change cancels it.
  @State private var pendingExit: PendingExit?
  @State private var pendingExitTask: Task<Void, Never>?
  @State private var pendingExitEscapeMonitor: Any?
  /// Arms auto-zoom-back only after the focused session has been observed
  /// idle in-place. This prevents "open an already-busy terminal" from
  /// looking like a fresh prompt submission.
  @State private var autoZoomBackArmedSessionID: AgentSession.ID?

  /// Board status/bucket that `⌘/` / `⌘⇧/` should keep moving through for the
  /// focused session. Captured when the user enters a card and preserved
  /// across idle → busy transitions so "answer this idle card, then next"
  /// moves to the next idle card instead of jumping into the busy bucket.
  @State private var nextInStateAnchor: FocusedSessionStatusSnapshot?

  /// Grace period after prompt submission before the auto-zoom-back fires.
  /// 3s feels long enough to watch the agent start without being in the way.
  private let pendingExitDelay: Duration = .seconds(3)

  /// Shared memory-footprint sampler for the toolbar chip + per-card
  /// pills. Created once in the `.task` block so one `ps` pass feeds
  /// every consumer on the board.
  @State private var footprintStore: SessionFootprintStore?

  @Dependency(ProcessFootprintClient.self) private var processFootprint

  private struct PendingExit: Equatable {
    let destination: AgentSession.ID?
    let startedAt: Date
  }

  private struct FocusedSessionStatusSnapshot: Equatable {
    let sessionID: AgentSession.ID
    let status: BoardSessionStatus
  }

  private struct ToolbarRepoStatus {
    let repository: Repository
    let worktreeURL: URL
    let refreshID: String
    let showsQuickDiffButton: Bool
    let allowsSyncActions: Bool
  }

  var body: some View {
    currentContent
    .toolbar(removing: .title)
    .toolbar { rootToolbar }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    // Dashboard rows are horizontal carousels, so only reserve two-finger
    // horizontal swipes for terminal → board navigation.
    .background(
      HorizontalSwipeNavigationBridge(
        isEnabled: store.focusedSessionID != nil,
        onSwipe: handleNavigationSwipe
      )
    )
    // Floating tray (stale hooks, draft cards, etc.) hovers over whichever
    // mode is active — board grid or full-screen terminal. Parked review
    // decisions stack above it: non-modal, so they never block the window.
    .overlay(alignment: .bottomTrailing) {
      VStack(alignment: .trailing, spacing: 10) {
        ReviewDecisionStackView(
          store: store,
          repositories: repositories,
          bottomInset: store.trayCards.isEmpty ? 16 : 0
        )
        BoardTrayView(store: store, repositories: repositories)
          .allowsHitTesting(!store.trayCards.isEmpty)
      }
    }
    // Hidden per-session watchers. Live at the root so busy/awaiting-input
    // transitions still trigger the auto-observer (and persist
    // lastKnownBusy) while the user is inside a full-screen terminal.
    .background(sessionStateWatchers)
    .onChange(of: pendingExit != nil) { _, isActive in
      if isActive {
        installPendingExitEscapeMonitor()
      } else {
        removePendingExitEscapeMonitor()
      }
    }
    .onDisappear { removePendingExitEscapeMonitor() }
    .task { ensureFootprintStore() }
    // Kick off the global PR-refresh scheduler. Idempotent: reducer
    // guards on `prRefreshSchedulerStarted` so any extra dispatches
    // (e.g. view re-creation under SwiftUI's discretion) are no-ops.
    .task { store.send(._startPRRefresher) }
    // Keep the PR Pulse monitor's repo list current. Re-fires whenever
    // the registered repositories change; newly added repos are fetched
    // immediately by the reducer.
    .task(id: repositories.ids) {
      store.send(
        .prPulseRepositoriesChanged(
          targets: repositories.map {
            PRPulseTarget(repositoryID: $0.id, rootPath: $0.rootURL.path(percentEncoded: false))
          }
        )
      )
    }
    .environment(\.sessionFootprintStore, footprintStore)
    // Global shortcuts available in both board and full-screen modes.
    .background(
      Button("") {
        store.send(.newTerminalRequested)
      }
      .keyboardShortcut("n", modifiers: .command)
      .hidden()
      .disabled(repositories.isEmpty)
    )
    // Mirror the focused session into the keyboard-nav highlight so that
    // entering a card (tap, Enter, ⌘.) updates the cursor, and the user
    // returns to that same card when they come back to the board.
    .onChange(of: store.focusedSessionID) { oldValue, newValue in
      if let newValue {
        highlightedSessionID = newValue
        selectedSessionIDs.removeAll()
      }
      resetNextInStateAnchor()
      // Any manual focus change invalidates a queued auto-exit —
      // otherwise the countdown would commit on top of the user's own
      // navigation (⌘B, ⌘-arrow, card tap, etc.).
      if oldValue != newValue {
        cancelPendingExit()
        armAutoZoomBack(for: newValue)
      }
    }
    .onChange(of: focusedSessionStatusSnapshot) { _, newValue in
      updateNextInStateAnchor(liveSnapshot: newValue)
    }
    // Auto-zoom-back scheduling. idle → busy means the user just
    // submitted a prompt; queue a timed hand-off instead of jumping
    // immediately so they can watch the agent start and optionally
    // cancel with Esc. busy → idle during the countdown means the
    // agent finished before we left — bail and stay.
    .onChange(of: focusedSessionBusyState) { oldValue, newValue in
      guard autoZoomBackOnPrompt else { return }
      guard let focusedID = store.focusedSessionID,
        let session = store.sessions.first(where: { $0.id == focusedID })
      else {
        autoZoomBackArmedSessionID = nil
        return
      }
      if oldValue == true, newValue == false {
        cancelPendingExit()
        autoZoomBackArmedSessionID = focusedID
        return
      }
      guard oldValue == false, newValue == true else { return }
      guard autoZoomBackArmedSessionID == focusedID,
        session.hasCompletedAtLeastOnce
      else { return }
      autoZoomBackArmedSessionID = nil
      schedulePendingExit(for: focusedID)
    }
    // Sheet lives at the root so it's reachable whether you're looking at
    // the board or at a full-screen terminal.
    .sheet(
      store: store.scope(state: \.$newTerminalSheet, action: \.newTerminalSheet)
    ) { sheetStore in
      NewTerminalSheet(store: sheetStore)
    }
    .sheet(
      store: store.scope(state: \.$linearInbox, action: \.linearInbox)
    ) { sheetStore in
      LinearInboxSheet(store: sheetStore)
    }
    .sheet(
      store: store.scope(state: \.$debugSheet, action: \.debugSheet)
    ) { sheetStore in
      DebugSessionSheetView(store: sheetStore)
    }
    .alert(
      "Rename session",
      isPresented: Binding(
        get: { renamingSessionID != nil },
        set: { if !$0 { renamingSessionID = nil } }
      ),
      presenting: renamingSessionID
    ) { id in
      TextField("Name", text: $renameDraft)
      Button("Cancel", role: .cancel) { renamingSessionID = nil }
      Button("Save") {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          store.send(.renameSession(id: id, newName: trimmed))
        }
        renamingSessionID = nil
      }
    }
    // Summary after a manual `git worktree prune` run.
    // Extracted into a ViewModifier to keep the SwiftUI type-checker
    // happy — the body's modifier chain is already long.
    .modifier(PruneAlertModifier(store: store))
    .modifier(PriorityTerminationAlertModifier(store: store))
    .modifier(DirtySessionRemovalConfirmationModifier(store: store))
    .modifier(WorktreeConflictAlertModifier(store: store))
    .modifier(
      PinnedExternalOverrideReconciler(
        store: store,
        repositories: repositories,
        worktreeInfoByID: worktreeInfoByID
      )
    )
    .sheet(
      isPresented: Binding(
        get: { store.isTrashSheetPresented },
        set: { if !$0 { store.send(.dismissTrashSheet) } }
      )
    ) {
      TrashSheet(store: store, repositories: repositories)
    }
    .modifier(ScriptTerminalSheetModifier(store: store, terminalManager: terminalManager))
  }

  @ViewBuilder
  private var currentContent: some View {
    if let focusedID = store.focusedSessionID,
      let session = store.sessions.first(where: { $0.id == focusedID })
    {
      let sessionStatus = classify(session)
      let sessionHasTab = sessionTabExists(session)
      FullScreenTerminalView(
        session: session,
        repositories: repositories,
        worktreeInfoByID: worktreeInfoByID,
        showsRepositoryNameInHeader: showsFocusedHeaderRepositoryName,
        terminalManager: terminalManager,
        onBackToBoard: { store.send(.focusSession(id: nil)) },
        onNewTerminal: { store.send(.newTerminalRequested) },
        onRerun: {
          store.send(
            .rerunDetachedSession(
              id: session.id,
              repositories: Array(repositories)
            )
          )
        },
        onRestoreShellLayout: (session.agent == nil && !session.isRemote)
          ? {
            store.send(
              .restoreShellSessionLayout(
                id: session.id,
                repositories: Array(repositories)
              )
            )
          }
          : nil,
        onResume: (session.agent != nil && BoardResumeEligibility.hasCapturedNativeSessionID(session))
          ? {
            store.send(
              .resumeDetachedSession(
                id: session.id,
                repositories: Array(repositories)
              )
            )
          }
          : nil,
        onResumePicker: (session.agent != nil && !BoardResumeEligibility.hasCapturedNativeSessionID(session))
          ? {
            store.send(
              .resumeDetachedSessionWithPicker(
                id: session.id,
                repositories: Array(repositories)
              )
            )
          }
          : nil,
        onPark: (sessionStatus != .parked)
          ? { putAwayFocusedSession { _ in .park } }
          : nil,
        onParkActive: (sessionStatus != .parked && sessionHasTab)
          ? { putAwayFocusedSession { _ in .standby } }
          : nil,
        onUnpark: (sessionStatus == .parked && sessionHasTab)
          ? { store.send(.unparkSession(id: session.id)) }
          : nil,
        // A live tab snoozes into Standby so the conversation is still there on wake.
        onSnooze: (sessionStatus != .parked)
          ? { option in
            putAwayFocusedSession { .snooze(option, keepAlive: sessionTabExists($0)) }
          }
          : nil,
        onRemove: {
          store.send(
            .requestRemoveFocusedSession(
              id: session.id,
              advanceTo: removalAdvanceTarget(removing: session.id)
            )
          )
        },
        onReconnect: session.isRemote
          ? { store.send(.reconnectRemoteSession(id: session.id)) }
          : nil,
        onRename: { beginRename(session.id) },
        onTogglePriority: { store.send(.togglePriority(id: session.id)) },
        serverLifecycle: store.serverLifecycleByWorkspace[session.currentWorkspacePath],
        onServerLifecycleRefresh: {
          store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: true))
        },
        onServerLifecycleStart: {
          store.send(.serverLifecycleStartTapped(sessionID: session.id))
        },
        onServerLifecycleStop: {
          store.send(.serverLifecycleStopTapped(sessionID: session.id))
        },
        onConvertToWorktree: { branchName in
          store.send(
            .convertSessionToWorktree(
              id: session.id,
              branchName: branchName,
              repositories: Array(repositories)
            )
          )
        },
        onSwitcherMove: { direction in openSwitcher(direction: direction) },
        onNextInCurrentState: { focusNextSessionInCurrentState() },
        onPreviousInCurrentState: { focusPreviousSessionInCurrentState() },
        nextInCurrentStateShortcut: AppShortcuts.nextTerminalInState.effective(from: shortcutOverrides),
        previousInCurrentStateShortcut: AppShortcuts.previousTerminalInState.effective(from: shortcutOverrides),
        onCycleGroup: { direction in
          store.send(.cycleGroup(from: session.id, direction: direction))
        },
        isInGroup: store.sessionGroups.contains { $0.contains(session.id) },
        onAutoObserverToggle: { store.send(.toggleAutoObserver(id: session.id)) },
        onAutoObserverPromptChanged: { prompt in
          store.send(.setAutoObserverPrompt(id: session.id, prompt: prompt))
        },
        onAutoObserverRunNow: { store.send(.autoObserverTriggered(id: session.id)) },
        onStartReviewLoop: {
          store.send(.startReviewLoop(id: session.id, repositories: Array(repositories)))
        },
        onOpenReviewLoopReviewer: { store.send(.openReviewLoopReviewer(id: session.id)) },
        onDiagnoseReviewLoop: { store.send(.diagnoseReviewLoop(id: session.id)) },
        onChooseReviewDecision: { choice in
          store.send(.reviewDecision(choice, sessionID: session.id))
        },
        onStopReviewLoop: { store.send(.stopReviewLoop(id: session.id)) },
        onDebug: {
          store.send(
            .debugSessionRequested(
              id: session.id,
              repositories: Array(repositories)
            )
          )
        },
        onRefreshWorktree: {
          store.send(.refreshWorktreeTapped(id: session.id))
        },
        onReferencesPopoverOpened: {
          store.send(.refreshPRReferences(id: session.id))
        },
        onRefreshPullRequests: {
          store.send(.refreshPRReferences(id: session.id, force: true))
        },
        isRefreshingPullRequests: session.references.contains { store.prRefreshInFlight.contains($0.dedupeKey) },
        onRemoveReference: { reference in
          store.send(.removeReference(id: session.id, dedupeKey: reference.dedupeKey))
        },
        pullRequestOwnership: .board(store, session: session),
        onRemoveNote: { noteID in
          store.send(.removeNote(sessionID: session.id, noteID: noteID))
        },
        prReferenceSnapshots: store.state.prReferenceSnapshots.forReferences(
          of: session,
          pulseFallback: store.state.prPulseSnapshots
        ),
        activeTerminalID: store.activeTerminalBySession[session.id] ?? session.primaryTerminalID,
        onSelectTerminal: { terminalID in
          store.send(.selectActiveTerminal(sessionID: session.id, terminalID: terminalID))
        },
        // No `session` capture here: see `FullScreenTerminalView.tabSelectionShortcuts`.
        onSelectTabDigit: { digit in
          store.send(.selectFocusedSessionTab(digit: digit))
        },
        onCycleTerminal: { step in
          store.send(.cycleFocusedSessionTab(step: step))
        },
        onAddShellTerminal: {
          store.send(
            .addShellTerminalToSession(
              id: session.id,
              repositories: Array(repositories)
            )
          )
        },
        onCloseTerminal: { terminalID in
          store.send(
            .removeAuxiliaryTerminal(
              sessionID: session.id,
              terminalID: terminalID,
              repositories: Array(repositories)
            )
          )
        },
        onConvertTerminalToSplit: { terminalID in
          store.send(
            .convertTerminalToSplit(
              sessionID: session.id,
              terminalID: terminalID,
              repositories: Array(repositories)
            )
          )
        },
        onConvertPaneToTab: { terminalID in
          store.send(
            .convertPaneToTab(
              sessionID: session.id,
              terminalID: terminalID,
              repositories: Array(repositories)
            )
          )
        }
      )
      .task(id: session.lastActivityAt) {
        store.send(.cardAppeared(id: session.id))
      }
      .task(id: session.id) {
        store.send(.serverLifecycleStatusRequested(sessionID: session.id, force: false))
      }
      .overlay {
        if isSessionSwitcherPresented {
          SessionSwitcherOverlay(
            sessions: switcherSessions,
            repositories: repositories,
            classify: { classify($0) },
            highlightedSessionID: $highlightedSessionID,
            onCommit: { commitSwitcher() },
            onCancel: { isSessionSwitcherPresented = false }
          )
        }
      }
      .overlay(alignment: .bottom) {
        if let pending = pendingExit {
          PendingExitBanner(
            destination: destinationLabel(pending.destination),
            startedAt: pending.startedAt,
            duration: pendingExitDelay,
            onCancel: { cancelPendingExit() },
          )
          .padding(.bottom, 24)
          .transition(.move(edge: .bottom).combined(with: .opacity))
        }
      }
      .animation(.easeOut(duration: 0.18), value: pendingExit)
    } else {
      boardContents
    }
  }

  private func beginRename(_ id: AgentSession.ID) {
    // Looked up at click time: a menu closure can hold an old copy of the name.
    guard let session = store.sessions.first(where: { $0.id == id }) else { return }
    renameDraft = session.displayName
    renamingSessionID = session.id
  }

  private func handleNavigationSwipe(_ swipe: HorizontalNavigationSwipe) -> Bool {
    guard !isSessionSwitcherPresented else { return false }

    switch swipe {
    case .left:
      guard store.focusedSessionID != nil else { return false }
      store.send(.focusSession(id: nil))
      return true

    case .right:
      guard store.focusedSessionID == nil,
        let id = forwardNavigationSessionID
      else { return false }
      selectedSessionIDs.removeAll()
      store.send(.focusSession(id: id))
      return true
    }
  }

  private var forwardNavigationSessionID: AgentSession.ID? {
    let visible = store.visibleSessions
    if let highlightedSessionID,
      visible.contains(where: { $0.id == highlightedSessionID })
    {
      return highlightedSessionID
    }
    return BoardNavOrder.order(visibleSessions: visible, classify: classify).first
  }

  private var focusedSessionStatusSnapshot: FocusedSessionStatusSnapshot? {
    guard let focusedID = store.focusedSessionID,
      let session = store.sessions.first(where: { $0.id == focusedID })
    else { return nil }
    return FocusedSessionStatusSnapshot(sessionID: focusedID, status: classify(session))
  }

  private func resetNextInStateAnchor() {
    nextInStateAnchor = focusedSessionStatusSnapshot
  }

  private func updateNextInStateAnchor(liveSnapshot: FocusedSessionStatusSnapshot?) {
    guard let liveSnapshot else {
      nextInStateAnchor = nil
      return
    }
    guard let anchor = nextInStateAnchor,
      anchor.sessionID == liveSnapshot.sessionID
    else {
      nextInStateAnchor = liveSnapshot
      return
    }
    if shouldPreserveNextInStateAnchor(anchor.status, liveStatus: liveSnapshot.status) {
      return
    }
    nextInStateAnchor = liveSnapshot
  }

  private func shouldPreserveNextInStateAnchor(
    _ anchorStatus: BoardSessionStatus,
    liveStatus: BoardSessionStatus
  ) -> Bool {
    BoardNavOrder.shouldPreserveNavAnchor(anchorStatus, liveStatus: liveStatus)
  }

  private func armAutoZoomBack(for focusedID: AgentSession.ID?) {
    guard let focusedID,
      let session = store.sessions.first(where: { $0.id == focusedID })
    else {
      autoZoomBackArmedSessionID = nil
      return
    }
    let isBusy = terminalManager.isAgentBusy(
      worktreeID: session.worktreeID,
      tabID: TerminalTabID(rawValue: session.id)
    )
    autoZoomBackArmedSessionID = isBusy ? nil : focusedID
  }

  // MARK: - Pending auto-exit

  private func schedulePendingExit(for focusedID: AgentSession.ID) {
    cancelPendingExit() // collapse any older countdown
    let destination = nextPendingDestination(excluding: focusedID)
    pendingExit = PendingExit(destination: destination, startedAt: Date())
    pendingExitTask = Task {
      try? await Task.sleep(for: pendingExitDelay)
      guard !Task.isCancelled else { return }
      await MainActor.run { commitPendingExit() }
    }
  }

  private func cancelPendingExit() {
    pendingExitTask?.cancel()
    pendingExitTask = nil
    pendingExit = nil
  }

  private func commitPendingExit() {
    guard let pending = pendingExit else { return }
    pendingExit = nil
    pendingExitTask = nil
    store.send(.focusSession(id: pending.destination))
  }

  private func installPendingExitEscapeMonitor() {
    guard pendingExitEscapeMonitor == nil else { return }
    pendingExitEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard pendingExit != nil else { return event }
      let plainModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      guard event.keyCode == 53, plainModifiers.isEmpty else {
        return event
      }
      cancelPendingExit()
      return nil
    }
  }

  private func removePendingExitEscapeMonitor() {
    guard let pendingExitEscapeMonitor else { return }
    NSEvent.removeMonitor(pendingExitEscapeMonitor)
    self.pendingExitEscapeMonitor = nil
  }

  /// Prefer `awaitingInput` (agent blocked on a permission prompt) over
  /// `waitingOnMe` (just idle). `nil` → fall back to the board.
  private func nextPendingDestination(
    excluding focusedID: AgentSession.ID
  ) -> AgentSession.ID? {
    let visible = store.visibleSessions.filter { $0.id != focusedID }
    if let s = visible.first(where: { classify($0) == .awaitingInput }) { return s.id }
    if let s = visible.first(where: { classify($0) == .waitingOnMe }) { return s.id }
    return nil
  }

  private func destinationLabel(_ id: AgentSession.ID?) -> String {
    guard let id, let session = store.sessions.first(where: { $0.id == id }) else {
      return "Returning to board"
    }
    return "Going to \(session.displayName)"
  }

  // MARK: - Session switcher

  /// Flat, repo-filtered session list the switcher cycles through.
  /// Uses `BoardNavOrder` to stay in sync with the board's arrow-key
  /// cursor.
  private var switcherSessions: [AgentSession] {
    let visible = store.visibleSessions
    let orderedIDs = BoardNavOrder.order(visibleSessions: visible, classify: classify)
    return orderedIDs.compactMap { id in visible.first(where: { $0.id == id }) }
  }

  /// Opens the switcher and pre-moves the cursor by ±1 so the first
  /// `⌘⌥←/→/↑/↓` press already shows the user where they're heading.
  private func openSwitcher(direction: Int) {
    let sessions = switcherSessions
    guard !sessions.isEmpty else { return }
    let ids = sessions.map(\.id)
    let currentIndex = highlightedSessionID.flatMap { ids.firstIndex(of: $0) }
      ?? (store.focusedSessionID.flatMap { ids.firstIndex(of: $0) } ?? 0)
    let next = (currentIndex + direction + ids.count) % ids.count
    highlightedSessionID = ids[next]
    isSessionSwitcherPresented = true
  }

  private func commitSwitcher() {
    isSessionSwitcherPresented = false
    if let id = highlightedSessionID, id != store.focusedSessionID {
      store.send(.focusSession(id: id))
    }
  }

  /// ⌘. — step to the next session in the same bucket. Sends `.focusForward`
  /// so the outgoing card is recorded on the back-stack (⌘⇧. returns to it).
  /// When there's no next card the destination is `nil`, which drops back to
  /// the board — the vim-safe way out of a full-screen terminal.
  private func focusNextSessionInCurrentState() {
    // Read focus at invocation time; rapid ⌘. repeats can arrive while SwiftUI still holds
    // an older shortcut closure.
    guard let currentID = store.focusedSessionID else { return }
    let currentStatusOverride = nextInStateAnchor?.sessionID == currentID
      ? nextInStateAnchor?.status
      : nil
    let destination = BoardNavOrder.nextInSameState(
      after: currentID,
      visibleSessions: store.visibleSessions,
      currentStatusOverride: currentStatusOverride,
      classify: classify
    )
    store.send(.focusForward(to: destination))
  }

  /// ⌘⇧. — walk the back-stack of cards this full-screen run came from. When
  /// there's nothing left on it (the common case: the user jumped straight
  /// into a card from the board), step backward through the current bucket
  /// instead of silently doing nothing — the mirror image of ⌘.
  private func focusPreviousSessionInCurrentState() {
    if hasUsableFocusHistory {
      store.send(.focusPreviousInHistory)
      return
    }
    guard let currentID = store.focusedSessionID else { return }
    let currentStatusOverride = nextInStateAnchor?.sessionID == currentID
      ? nextInStateAnchor?.status
      : nil
    guard
      let destination = BoardNavOrder.previousInSameState(
        before: currentID,
        visibleSessions: store.visibleSessions,
        currentStatusOverride: currentStatusOverride,
        classify: classify
      )
    else { return }
    store.send(.focusSession(id: destination))
  }

  /// Mirrors the reducer's `.focusPreviousInHistory` filter: entries pointing
  /// at removed or filtered-out cards are dead weight, so a trail made only of
  /// those counts as empty and hands over to the bucket walk.
  private var hasUsableFocusHistory: Bool {
    let visibleIDs = Set(store.visibleSessions.map(\.id))
    return store.focusHistory.contains { $0 != store.focusedSessionID && visibleIDs.contains($0) }
  }

  /// Park / Standby / Snooze from the full-screen view: put the card away and
  /// step to the next card in its bucket (same target as Remove), dropping
  /// to the board only when it was the bucket's only card.
  ///
  /// Reads the focused session at click time: the header `Menu` can keep the
  /// closures of the card shown earlier, because the view stays mounted while
  /// focus steps between cards. A captured id then re-parks that earlier card
  /// and leaves the visible one where it is.
  private func putAwayFocusedSession(_ mode: (AgentSession) -> BoardFeature.PutAwayMode) {
    guard let id = store.focusedSessionID,
      let session = store.sessions.first(where: { $0.id == id })
    else { return }
    store.send(
      .putAwayFocusedSession(
        id: id,
        mode: mode(session),
        advanceTo: removalAdvanceTarget(removing: id),
        repositories: Array(repositories)
      )
    )
  }

  /// Where focus should land after removing the focused card `id`. Mirrors
  /// ⌘/ "next in current state" so deleting an unwanted terminal keeps you
  /// stepping through the same bucket instead of dropping to the board.
  /// Prefers the next card in the bucket; falls back to the previous one
  /// when removing the bucket's last card; `nil` (→ board) when it was the
  /// only card in its bucket.
  private func removalAdvanceTarget(removing id: AgentSession.ID) -> AgentSession.ID? {
    let statusOverride = nextInStateAnchor?.sessionID == id ? nextInStateAnchor?.status : nil
    let visible = store.visibleSessions
    if let next = BoardNavOrder.nextInSameState(
      after: id,
      visibleSessions: visible,
      currentStatusOverride: statusOverride,
      classify: classify
    ) {
      return next
    }
    return BoardNavOrder.previousInSameState(
      before: id,
      visibleSessions: visible,
      currentStatusOverride: statusOverride,
      classify: classify
    )
  }

  /// Status chip shown in the window toolbar. On the board it summarizes
  /// the single repo in context; in a full-screen terminal it follows the
  /// active pane's current directory so the top chrome stays consistent.
  private var toolbarRepoStatus: ToolbarRepoStatus? {
    if let focusedID = store.focusedSessionID,
      let session = store.sessions.first(where: { $0.id == focusedID }),
      !session.isRemote,
      let repository = repositories[id: session.repositoryID]
    {
      let worktreeURL = terminalStatusWorktreeURL(for: session)
      return ToolbarRepoStatus(
        repository: repository,
        worktreeURL: worktreeURL,
        refreshID: "\(session.id.uuidString)#\(worktreeURL.path(percentEncoded: false))",
        showsQuickDiffButton: false,
        allowsSyncActions: false
      )
    }

    guard let repository = statusRepository else { return nil }
    return ToolbarRepoStatus(
      repository: repository,
      worktreeURL: repository.rootURL,
      refreshID: repository.id,
      showsQuickDiffButton: true,
      allowsSyncActions: true
    )
  }

  /// Whether the focused-terminal breadcrumb should repeat the repository
  /// name. The toolbar picker already displays it for single-repo context
  /// (one registered repo, or one explicit selection), so keep the second
  /// header line cleaner in that case.
  private var showsFocusedHeaderRepositoryName: Bool {
    guard repositories.count > 1 else { return false }
    guard !store.filters.showsAllRepositories else { return true }
    let selected = repositories.filter { store.filters.selectedRepositoryIDs.contains($0.id) }
    return selected.count != 1
  }

  /// Repo shown by the board toolbar status chip. We only show this when
  /// exactly one repo is in context (single registered repo, or a single
  /// explicit filter selection), and only while the dashboard is visible.
  private var statusRepository: Repository? {
    guard store.focusedSessionID == nil else { return nil }
    if repositories.count == 1 {
      return repositories.first
    }
    guard !store.filters.showsAllRepositories else { return nil }
    let selected = repositories.filter { store.filters.selectedRepositoryIDs.contains($0.id) }
    guard selected.count == 1 else { return nil }
    return selected.first
  }

  private func terminalStatusWorktreeURL(for session: AgentSession) -> URL {
    activeTerminalWorkingDirectory(for: session)
      ?? URL(fileURLWithPath: session.currentWorkspacePath).standardizedFileURL
  }

  private func activeTerminalWorkingDirectory(for session: AgentSession) -> URL? {
    guard let worktree = resolveFocusedWorktree(for: session) else { return nil }
    let state = terminalManager.state(for: worktree) { false }
    let tabID = TerminalTabID(rawValue: session.id)
    return state.activeWorkingDirectory(for: tabID)
  }

  private func resolveFocusedWorktree(for session: AgentSession) -> Worktree? {
    let tabID = TerminalTabID(rawValue: session.id)
    guard terminalManager.sessionTabExists(worktreeID: session.worktreeID, tabID: tabID) else {
      return nil
    }
    let url = URL(fileURLWithPath: session.worktreeID).standardizedFileURL
    let repository = repositories[id: session.repositoryID]
    let discovered = repository?.worktrees.first(where: { $0.id == session.worktreeID })
    return Worktree(
      id: session.worktreeID,
      name: discovered?.name ?? url.lastPathComponent,
      detail: discovered?.detail ?? "",
      workingDirectory: discovered?.workingDirectory ?? url,
      repositoryRootURL: repository?.rootURL.standardizedFileURL ?? url,
      createdAt: discovered?.createdAt,
      branch: discovered?.branch
    )
  }

  @ToolbarContentBuilder
  private var rootToolbar: some ToolbarContent {
    ToolbarItem(placement: .navigation) {
      HStack(spacing: 8) {
        RepoPickerButton(
          repositories: repositories,
          filters: store.filters,
          onToggleRepository: handleToggleRepository,
          onFocusRepository: handleFocusRepository,
          onShowAll: handleShowAllRepositories,
          onAddRepository: onAddRepository,
          onConfigureRepositories: onConfigureRepositories
        )
        if !store.sessionGroups.isEmpty {
          SessionGroupsButton(store: store)
        }
        if store.focusedSessionID == nil {
          BoardSearchField(store: store)
        }
        LiveBoardVitalsChip(
          store: store,
          terminalManager: terminalManager,
          repositories: repositories,
          worktreeInfoByID: worktreeInfoByID
        )
        PRPulseButton(store: store, repositories: repositories, sessionStatus: classify)
        if let footprintStore {
          FootprintChip(store: footprintStore)
        }
      }
    }
    ToolbarItem(placement: .principal) {
      if let toolbarRepoStatus {
        RepoStatusChip(
          repository: toolbarRepoStatus.repository,
          worktreeURL: toolbarRepoStatus.worktreeURL,
          refreshID: toolbarRepoStatus.refreshID,
          showsQuickDiffButton: toolbarRepoStatus.showsQuickDiffButton,
          allowsSyncActions: toolbarRepoStatus.allowsSyncActions
        )
        .fixedSize()
        .id(toolbarRepoStatus.refreshID)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
        .animation(.snappy(duration: 0.2), value: toolbarRepoStatus.refreshID)
      }
    }
    // Push the + button to the far right so there's breathing room
    // between the title/repo block and the action.
    ToolbarSpacer(.flexible)
    ToolbarItem(placement: .primaryAction) {
      Button {
        store.send(.newTerminalRequested)
      } label: {
        Label("New Terminal", systemImage: "plus")
      }
      .help("New Terminal (⌘N)")
      .disabled(repositories.isEmpty)
    }
    ToolbarItem(placement: .primaryAction) {
      Button {
        store.send(.openLinearInbox(repositories: Array(repositories)))
      } label: {
        Label("Linear Inbox", systemImage: "tray.and.arrow.down")
      }
      .help("Import Linear tickets to triage and start sessions on")
      .disabled(repositories.isEmpty)
    }
    ToolbarItem(placement: .primaryAction) {
      Button {
        matrixLayoutEnabled.toggle()
      } label: {
        Label(
          matrixLayoutEnabled ? "Carousel Layout" : "Matrix Layout",
          systemImage: matrixLayoutEnabled ? "rectangle.split.3x1" : "square.grid.3x3"
        )
      }
      .keyboardShortcut("m", modifiers: [.command, .shift])
      .help(
        matrixLayoutEnabled
          ? "Switch to carousel layout — one scrolling row per bucket (⇧⌘M)"
          : "Switch to matrix layout — wrap all cards into a grid (⇧⌘M)"
      )
    }
    ToolbarItem(placement: .primaryAction) {
      Button {
        autoZoomBackOnPrompt.toggle()
      } label: {
        Label(
          "Auto-return to board",
          systemImage: autoZoomBackOnPrompt
            ? "arrow.uturn.left.circle.fill"
            : "arrow.uturn.left.circle"
        )
      }
      .help(
        autoZoomBackOnPrompt
          ? "Auto-return to board after submitting a prompt (on) — click to disable"
          : "Auto-return to board after submitting a prompt (off) — click to enable"
      )
    }
    ToolbarItem(placement: .primaryAction) {
      Button {
        store.send(.openTrashSheet)
      } label: {
        let count = store.trashedSessions.count
        if count > 0 {
          Label("Archive (\(count))", systemImage: "archivebox")
        } else {
          Label("Archive", systemImage: "archivebox")
        }
      }
      .help(
        store.trashedSessions.isEmpty
          ? "Open cleanup archive (removed cards + worktrees)"
          : "Open cleanup archive — \(store.trashedSessions.count) recoverable card(s)"
      )
    }
  }

  private func handleToggleRepository(_ repositoryID: Repository.ID) {
    store.send(.toggleRepository(id: repositoryID))
    reconcileFocusedSessionAfterRepositoryFilterChange()
  }

  private func handleFocusRepository(_ repositoryID: Repository.ID) {
    store.send(.focusRepository(id: repositoryID))
    reconcileFocusedSessionAfterRepositoryFilterChange()
  }

  private func handleShowAllRepositories() {
    store.send(.showAllRepositories)
    reconcileFocusedSessionAfterRepositoryFilterChange()
  }

  /// Fallback after a repo-filter change. The reducer first restores the
  /// location remembered for the new selection (see
  /// `BoardFeature.switchRepositoryFilter`). If nothing was remembered and
  /// the focused terminal left scope, jump to the first visible session for
  /// the newly selected repo, or the board if that repo has no sessions yet.
  private func reconcileFocusedSessionAfterRepositoryFilterChange() {
    guard let focusedID = store.focusedSessionID else { return }
    if let focusedSession = store.sessions.first(where: { $0.id == focusedID }),
      store.filters.includes(repositoryID: focusedSession.repositoryID)
    {
      return
    }
    let destination = BoardNavOrder.order(
      visibleSessions: store.visibleSessions,
      classify: classify
    ).first
    store.send(.focusSession(id: destination))
  }

  private var boardContents: some View {
    BoardView(
      store: store,
      repositories: repositories,
      worktreeInfoByID: worktreeInfoByID,
      terminalManager: terminalManager,
      classify: { classify($0) },
      onAddRepository: onAddRepository,
      onRenameSession: { session in beginRename(session.id) },
      highlightedSessionID: $highlightedSessionID,
      selectedSessionIDs: $selectedSessionIDs
    )
  }

  /// Busy state of whichever session is currently focused, if any.
  /// `.onChange` on this drives the auto-zoom-back-on-prompt behavior.
  /// Reading `terminalManager.isAgentBusy(...)` within this computed
  /// property hooks into @Observable tracking so the value refreshes
  /// when the agent's busy flag flips.
  private var focusedSessionBusyState: Bool {
    guard let focusedID = store.focusedSessionID,
      let session = store.sessions.first(where: { $0.id == focusedID })
    else { return false }
    return terminalManager.isAgentBusy(
      worktreeID: session.worktreeID,
      tabID: TerminalTabID(rawValue: session.id)
    )
  }

  /// Status derivation lives in `BoardSessionClassifier` (shared with the
  /// remote-control MCP tools so remote and on-screen status can't drift).
  private var sessionClassifier: BoardSessionClassifier {
    BoardSessionClassifier(
      terminalManager: terminalManager,
      prReferenceSnapshots: store.state.prReferenceSnapshots,
      reinitializingSessionIDs: store.reinitializingSessionIDs,
      repositories: repositories,
      worktreeInfoByID: worktreeInfoByID,
      allSessions: store.sessions
    )
  }

  private func classify(_ session: AgentSession) -> BoardSessionStatus {
    sessionClassifier.classify(session)
  }

  private func matchedPullRequest(for session: AgentSession) -> GithubPullRequest? {
    sessionClassifier.matchedPullRequest(for: session)
  }

  private func sessionTabExists(_ session: AgentSession, tabID: TerminalTabID? = nil) -> Bool {
    terminalManager.sessionTabExists(
      worktreeID: session.worktreeID,
      tabID: tabID ?? TerminalTabID(rawValue: session.id)
    )
  }

  /// Produces `SessionAnchor`s — one per live session that has a
  /// foreground PID — for the footprint chip. Sessions without an
  /// active surface (detached, disconnected, not yet spawned) are
  /// omitted; they have no tree to attribute.
  private func collectSessionAnchors() -> [SessionAnchor] {
    store.sessions.compactMap { session in
      let tabID = TerminalTabID(rawValue: session.id)
      guard
        let pid = terminalManager.foregroundPID(
          worktreeID: session.worktreeID,
          tabID: tabID
        )
      else { return nil }
      return SessionAnchor(sessionID: session.id, anchorPID: pid)
    }
  }

  /// Instantiates the shared `SessionFootprintStore` on first appear
  /// and wires its anchor provider against the latest `store.sessions`
  /// so per-session attribution reflects the board's current state on
  /// every sample tick.
  private func ensureFootprintStore() {
    guard footprintStore == nil else { return }
    let created = SessionFootprintStore(sample: processFootprint.sample)
    created.setAnchorProvider { collectSessionAnchors() }
    footprintStore = created
  }

  /// One hidden watcher per session, regardless of which mode (board or
  /// full-screen) is currently rendered. Forwards busy/status edges to
  /// the reducer so auto-observer triggers fire even while the cards
  /// are torn down inside a focused session.
  @ViewBuilder
  private var sessionStateWatchers: some View {
    ForEach(store.sessions) { session in
      SessionStateWatcher(
        session: session,
        terminalManager: terminalManager,
        classify: { classify($0) },
        onBusyStateChange: { terminalID, newBusy in
          store.send(.updateSessionBusyState(id: session.id, terminalID: terminalID, busy: newBusy))
        },
        onBusyToIdleTransition: {
          store.send(.markSessionCompletedOnce(id: session.id))
          store.send(.cardAppeared(id: session.id))
          store.send(.autoObserverTriggered(id: session.id))
        },
        onAwaitingInputEntered: {
          store.send(.autoObserverTriggered(id: session.id))
        },
        onPriorityTermination: { status in
          store.send(.prioritySessionTerminated(id: session.id, status: status))
        },
        onStatusObserved: { status in
          store.send(.sessionStatusObserved(id: session.id, status: status))
        },
        onTabPresenceObserved: { exists in
          store.send(.sessionTabPresenceObserved(id: session.id, exists: exists))
        }
      )
    }
  }

}

private struct PriorityTerminationAlertModifier: ViewModifier {
  @Bindable var store: StoreOf<BoardFeature>

  func body(content: Content) -> some View {
    content.alert(
      store.priorityTerminationAlert?.title ?? "Priority session terminated",
      isPresented: Binding(
        get: { store.priorityTerminationAlert != nil },
        set: { if !$0 { store.send(.dismissPriorityTerminationAlert) } }
      ),
      presenting: store.priorityTerminationAlert
    ) { alert in
      Button("Open Session") {
        store.send(.dismissPriorityTerminationAlert)
        store.send(.focusSession(id: alert.sessionID))
      }
      Button("Dismiss", role: .cancel) {
        store.send(.dismissPriorityTerminationAlert)
      }
    } message: { alert in
      Text(alert.message)
    }
  }
}

private struct DirtySessionRemovalConfirmationModifier: ViewModifier {
  @Bindable var store: StoreOf<BoardFeature>

  func body(content: Content) -> some View {
    content.alert(
      store.dirtySessionRemovalConfirmation?.title ?? "Remove dirty worktree?",
      isPresented: Binding(
        get: { store.dirtySessionRemovalConfirmation != nil },
        set: { if !$0 { store.send(.dismissDirtySessionRemovalConfirmation) } }
      ),
      presenting: store.dirtySessionRemovalConfirmation
    ) { confirmation in
      Button("Remove Anyway", role: .destructive) {
        store.send(.confirmDirtySessionRemoval(id: confirmation.sessionID))
      }
      Button("Cancel", role: .cancel) {
        store.send(.dismissDirtySessionRemovalConfirmation)
      }
    } message: { confirmation in
      Text(confirmation.message)
    }
  }
}

// MARK: - Prune alert

/// Lifts the prune-summary alert out of `BoardRootView.body` into its own
/// ViewModifier. The root view's modifier chain was long enough to push
/// the Swift type-checker past its "reasonable time" budget; extracting
/// this branch keeps body compilable without changing behaviour.
/// Presents a blocking script's terminal tab over the board. Extracted
/// into a ViewModifier for the same reason as the alert modifiers above —
/// the body's chain is already at the type-checker's limit.
private struct ScriptTerminalSheetModifier: ViewModifier {
  @Bindable var store: StoreOf<BoardFeature>
  let terminalManager: WorktreeTerminalManager

  func body(content: Content) -> some View {
    content.sheet(
      item: Binding(
        get: { store.scriptTerminal },
        set: { if $0 == nil { store.send(.dismissScriptTerminal) } }
      )
    ) { presentation in
      ScriptTerminalSheet(
        presentation: presentation,
        terminalManager: terminalManager,
        onDismiss: { store.send(.dismissScriptTerminal) }
      )
    }
  }
}

private struct PruneAlertModifier: ViewModifier {
  @Bindable var store: StoreOf<BoardFeature>

  func body(content: Content) -> some View {
    content.alert(
      title,
      isPresented: Binding(
        get: { store.pruneAlert != nil },
        set: { if !$0 { store.send(.dismissPruneAlert) } }
      ),
      presenting: store.pruneAlert,
      actions: buttons,
      message: { alert in Text(message(for: alert)) }
    )
  }

  private var title: String {
    guard let name = store.pruneAlert?.repositoryName else { return "Prune worktrees" }
    return "Prune \(name)"
  }

  @ViewBuilder
  private func buttons(for alert: BoardFeature.PruneAlertState) -> some View {
    switch alert.outcome {
    case .success(_, let orphanSessionIDs) where !orphanSessionIDs.isEmpty:
      Button("Remove orphans", role: .destructive) {
        store.send(.confirmPruneOrphans(sessionIDs: orphanSessionIDs))
      }
      Button("Keep", role: .cancel) { store.send(.dismissPruneAlert) }
    case .success, .failure:
      Button("OK", role: .cancel) { store.send(.dismissPruneAlert) }
    }
  }

  private func message(for alert: BoardFeature.PruneAlertState) -> String {
    switch alert.outcome {
    case .success(let prunedCount, let orphanSessionIDs):
      return successMessage(prunedCount: prunedCount, orphanCount: orphanSessionIDs.count)
    case .failure(let message):
      return message
    }
  }

  private func successMessage(prunedCount: Int, orphanCount: Int) -> String {
    switch (prunedCount, orphanCount) {
    case (0, 0):
      return "Nothing to prune."
    case (let n, 0):
      return "Pruned \(n) stale worktree \(n == 1 ? "ref" : "refs")."
    case (0, let m):
      return
        "No stale refs, but found \(m) orphan session \(m == 1 ? "card" : "cards") "
        + "(worktree is gone from disk). Remove them?"
    case (let n, let m):
      return
        "Pruned \(n) stale worktree \(n == 1 ? "ref" : "refs"). "
        + "Found \(m) orphan session \(m == 1 ? "card" : "cards") "
        + "(worktree is gone from disk). Remove them?"
    }
  }
}

/// Surfaces `BoardFeature.worktreeConflictAlert` — the recovery UI for
/// "branch is already used by worktree at <other path>". Three buttons:
/// Reuse the existing checkout, Delete it and recreate at the new
/// path, or Cancel.
private struct WorktreeConflictAlertModifier: ViewModifier {
  @Bindable var store: StoreOf<BoardFeature>

  func body(content: Content) -> some View {
    content.alert(
      store.worktreeConflictAlert?.title ?? "Branch already checked out",
      isPresented: Binding(
        get: { store.worktreeConflictAlert != nil },
        set: { if !$0 { store.send(.dismissWorktreeConflictAlert) } }
      ),
      presenting: store.worktreeConflictAlert
    ) { _ in
      Button("Reuse existing") {
        store.send(.worktreeConflictReuseTapped)
      }
      Button("Delete & recreate", role: .destructive) {
        store.send(.worktreeConflictDeleteAndRecreateTapped)
      }
      Button("Cancel", role: .cancel) {
        store.send(.dismissWorktreeConflictAlert)
      }
    } message: { alert in
      Text(alert.message)
    }
  }
}

/// Auto-clears pinned `Waiting on External` overrides when the underlying
/// PR transitions out of an external-wait state (review arrived, CI
/// settled, PR merged/closed). Sessions with no matched PR never
/// auto-clear — a pin without a PR is treated as a pure user signal that
/// the agent is parked on something Supacool can't introspect (Slack
/// thread, email, manual deployment, …).
private struct PinnedExternalOverrideReconciler: ViewModifier {
  @Bindable var store: StoreOf<BoardFeature>
  let repositories: IdentifiedArrayOf<Repository>
  let worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry]

  @State private var baseline: [AgentSession.ID: Bool] = [:]

  func body(content: Content) -> some View {
    content.onChange(of: snapshot, initial: true) { _, current in
      reconcile(current: current)
    }
  }

  private var snapshot: [AgentSession.ID: Bool] {
    var out: [AgentSession.ID: Bool] = [:]
    for session in store.sessions where session.manualStatusOverride == .waitingForChecks {
      guard let pullRequest = matchedPullRequest(for: session) else { continue }
      out[session.id] = BoardPullRequestChecks.isWaitingExternal(pullRequest)
    }
    return out
  }

  private func reconcile(current: [AgentSession.ID: Bool]) {
    baseline = baseline.filter { current.keys.contains($0.key) }
    for (id, isExternalNow) in current {
      if isExternalNow {
        baseline[id] = true
      } else if baseline[id] == true {
        store.send(.setManualStatusOverride(id: id, status: nil))
      } else {
        baseline[id] = false
      }
    }
  }

  private func matchedPullRequest(for session: AgentSession) -> GithubPullRequest? {
    guard let repo = repositories[id: session.repositoryID] else { return nil }
    let rootPath = repo.rootURL.standardizedFileURL.path(percentEncoded: false)
    let workspacePath = session.currentWorkspacePath
    guard workspacePath != rootPath else { return nil }
    guard let worktree = repo.worktrees.first(where: { $0.id == workspacePath }) else {
      return nil
    }
    guard let pullRequest = worktreeInfoByID[workspacePath]?.pullRequest else { return nil }
    guard pullRequest.headRefName == nil || pullRequest.headRefName == worktree.name else {
      return nil
    }
    return pullRequest
  }
}

/// Isolated toolbar host for `BoardVitalsChip`. Keeps `BoardRootView.body`
/// from subscribing to every visible session's live busy/awaiting state while
/// the user is inside a full-screen terminal.
private struct LiveBoardVitalsChip: View {
  let store: StoreOf<BoardFeature>
  let terminalManager: WorktreeTerminalManager
  let repositories: IdentifiedArrayOf<Repository>
  let worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry]

  var body: some View {
    let visible = store.visibleSessions
    if !visible.isEmpty {
      let classifier = BoardSessionClassifier(
        terminalManager: terminalManager,
        prReferenceSnapshots: store.state.prReferenceSnapshots,
        reinitializingSessionIDs: store.reinitializingSessionIDs,
        repositories: repositories,
        worktreeInfoByID: worktreeInfoByID,
        allSessions: store.sessions
      )
      BoardVitalsChip(
        vitals: BoardVitals.tally(sessions: visible, classify: classifier.classify)
      )
    }
  }
}
