import ComposableArchitecture
import SwiftUI

/// Single fleet-wide hidden observer replacing N per-session SwiftUI watcher
/// views. Lives as an isolated leaf view under `BoardRootView` so observing
/// `terminalManager` busy/awaiting state across all sessions never invalidates
/// `BoardRootView.body` or `FullScreenTerminalView.body`, and shares a single
/// `BoardSessionClassifier` / `PullRequestOwnershipIndex` across all sessions.
struct SessionFleetStateWatcher: View {
  let store: StoreOf<BoardFeature>
  let terminalManager: WorktreeTerminalManager
  let repositories: IdentifiedArrayOf<Repository>
  let worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry]

  @State private var previous: [AgentSession.ID: WatchedSession] = [:]

  private struct WatchedSession: Equatable {
    let isBusy: Bool
    let busyByTerminal: [UUID: Bool]
    let status: BoardSessionStatus
    let tabExists: Bool
    let isPriority: Bool
  }

  private var currentSnapshot: [AgentSession.ID: WatchedSession] {
    let sessions = store.sessions
    guard !sessions.isEmpty else { return [:] }
    let classifier = BoardSessionClassifier(
      terminalManager: terminalManager,
      prReferenceSnapshots: store.state.prReferenceSnapshots,
      reinitializingSessionIDs: store.reinitializingSessionIDs,
      repositories: repositories,
      worktreeInfoByID: worktreeInfoByID,
      allSessions: sessions
    )
    var snapshot: [AgentSession.ID: WatchedSession] = [:]
    snapshot.reserveCapacity(sessions.count)
    for session in sessions {
      let tabExists = terminalManager.sessionTabExists(
        worktreeID: session.worktreeID,
        tabID: TerminalTabID(rawValue: session.id)
      )
      let isBusy: Bool
      let busyByTerminal: [UUID: Bool]
      if tabExists {
        isBusy = terminalManager.isSessionBusy(for: session)
        var perTerminal: [UUID: Bool] = [:]
        perTerminal.reserveCapacity(session.busyTrackedTerminals.count)
        for terminal in session.busyTrackedTerminals {
          if terminal.hostTabID != nil {
            perTerminal[terminal.id] = terminalManager.isAgentSurfaceBusy(
              worktreeID: session.worktreeID,
              surfaceID: terminal.id
            )
          } else {
            perTerminal[terminal.id] = terminalManager.isAgentBusy(
              worktreeID: session.worktreeID,
              tabID: TerminalTabID(rawValue: terminal.id)
            )
          }
        }
        busyByTerminal = perTerminal
      } else {
        isBusy = false
        busyByTerminal = [:]
      }
      snapshot[session.id] = WatchedSession(
        isBusy: isBusy,
        busyByTerminal: busyByTerminal,
        status: classifier.classify(session),
        tabExists: tabExists,
        isPriority: session.isPriority
      )
    }
    return snapshot
  }

  var body: some View {
    let snapshot = currentSnapshot
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .onAppear {
        reconcile(next: snapshot, isInitialMount: true)
      }
      .onChange(of: snapshot) { _, next in
        reconcile(next: next, isInitialMount: false)
      }
  }

  private func reconcile(next: [AgentSession.ID: WatchedSession], isInitialMount: Bool) {
    let prior = previous
    previous = next

    let sessionsByID: [AgentSession.ID: AgentSession] =
      isInitialMount
      ? Dictionary(store.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      : [:]

    for (id, current) in next {
      guard let old = prior[id] else {
        // Newly mounted or newly created session.
        store.send(.sessionTabPresenceObserved(id: id, exists: current.tabExists))
        store.send(.sessionStatusObserved(id: id, status: current.status))
        if let session = sessionsByID[id] ?? store.sessions.first(where: { $0.id == id }) {
          for terminal in session.busyTrackedTerminals {
            if let liveBusy = current.busyByTerminal[terminal.id], terminal.lastKnownBusy != liveBusy {
              store.send(.updateSessionBusyState(id: id, terminalID: terminal.id, busy: liveBusy))
            }
          }
        }
        continue
      }

      if old.isBusy && !current.isBusy {
        store.send(.markSessionCompletedOnce(id: id))
        store.send(.cardAppeared(id: id))
        store.send(.autoObserverTriggered(id: id))
      }

      if old.busyByTerminal != current.busyByTerminal {
        for (terminalID, busy) in current.busyByTerminal where old.busyByTerminal[terminalID] != busy {
          store.send(.updateSessionBusyState(id: id, terminalID: terminalID, busy: busy))
        }
      }

      if old.status != current.status {
        store.send(.sessionStatusObserved(id: id, status: current.status))
        if old.status != .awaitingInput && current.status == .awaitingInput {
          store.send(.autoObserverTriggered(id: id))
        }
        if current.isPriority, SessionStateWatcher.didTerminate(from: old.status, to: current.status) {
          store.send(.prioritySessionTerminated(id: id, status: current.status))
        }
      }

      if old.tabExists != current.tabExists {
        store.send(.sessionTabPresenceObserved(id: id, exists: current.tabExists))
      }
    }
  }
}

/// Hidden per-session observer that watches busy/status transitions and
/// forwards them to the BoardFeature reducer. Lives at the BoardRootView
/// level (not on the cards) so it keeps firing while the user is inside
/// a full-screen terminal — without this, auto-observer wouldn't trigger
/// for the focused session because its card is torn down during the
/// board → terminal transition.
struct SessionStateWatcher: View {
  let session: AgentSession
  let terminalManager: WorktreeTerminalManager
  let classify: (AgentSession) -> BoardSessionStatus
  /// Per-terminal busy persistence: (terminalID, newBusy). Fired for each
  /// tracked terminal whose live busy state changed, so every agent keeps
  /// its own `lastKnownBusy` for the relaunch detached/interrupted split.
  let onBusyStateChange: (UUID, Bool) -> Void
  let onBusyToIdleTransition: () -> Void
  let onAwaitingInputEntered: () -> Void
  let onPriorityTermination: (BoardSessionStatus) -> Void
  let onStatusObserved: (BoardSessionStatus) -> Void
  let onTabPresenceObserved: (Bool) -> Void

  /// Session-level busy (any agent tab busy) — drives the busy→idle
  /// completion edge, not persistence.
  private var isBusyNow: Bool {
    terminalManager.isSessionBusy(for: session)
  }

  /// Live busy per busy-tracked terminal. Tab terminals read the tab's
  /// fused busy; adopted pane terminals read their own surface's latch.
  private var busyByTerminal: [UUID: Bool] {
    var result: [UUID: Bool] = [:]
    for terminal in session.busyTrackedTerminals {
      if terminal.hostTabID != nil {
        result[terminal.id] = terminalManager.isAgentSurfaceBusy(
          worktreeID: session.worktreeID,
          surfaceID: terminal.id
        )
      } else {
        result[terminal.id] = terminalManager.isAgentBusy(
          worktreeID: session.worktreeID,
          tabID: TerminalTabID(rawValue: terminal.id)
        )
      }
    }
    return result
  }

  private var status: BoardSessionStatus { classify(session) }

  private var tabExistsNow: Bool {
    terminalManager.sessionTabExists(
      worktreeID: session.worktreeID,
      tabID: TerminalTabID(rawValue: session.id)
    )
  }

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .onChange(of: isBusyNow) { oldValue, newValue in
        if oldValue && !newValue {
          onBusyToIdleTransition()
        }
      }
      .onChange(of: busyByTerminal) { oldValue, newValue in
        // Persist per-terminal busy so relaunches can tell .detached
        // (was idle) from .interrupted (was working) for EACH agent.
        for (terminalID, busy) in newValue where oldValue[terminalID] != busy {
          onBusyStateChange(terminalID, busy)
        }
      }
      .onChange(of: status) { oldValue, newValue in
        onStatusObserved(newValue)
        // Fire auto-observer when the session enters awaiting-input.
        if oldValue != .awaitingInput && newValue == .awaitingInput {
          onAwaitingInputEntered()
        }
        if session.isPriority, Self.didTerminate(from: oldValue, to: newValue) {
          onPriorityTermination(newValue)
        }
      }
      .onChange(of: tabExistsNow) { _, newValue in
        onTabPresenceObserved(newValue)
      }
      .onAppear {
        onTabPresenceObserved(tabExistsNow)
        onStatusObserved(status)
        // Reconcile: if a stored busy flag doesn't match reality at
        // mount time (e.g. freshly loaded), sync it once — per terminal.
        let live = busyByTerminal
        for terminal in session.busyTrackedTerminals {
          if let liveBusy = live[terminal.id], terminal.lastKnownBusy != liveBusy {
            onBusyStateChange(terminal.id, liveBusy)
          }
        }
      }
  }

  static func didTerminate(
    from oldValue: BoardSessionStatus,
    to newValue: BoardSessionStatus
  ) -> Bool {
    guard oldValue != newValue else { return false }
    guard newValue == .detached || newValue == .interrupted else { return false }
    switch oldValue {
    case .inProgress, .waitingForChecks, .waitingOnMe, .awaitingInput, .fresh:
      return true
    case .detached, .interrupted, .parked, .disconnected:
      return false
    }
  }
}
