import AppKit
import CoreGraphics
import Dependencies
import Foundation
import GhosttyKit
import Observation
import Sharing

private let blockingScriptLogger = SupaLogger("BlockingScript")
private let layoutLogger = SupaLogger("Layout")
private let terminalStateLogger = SupaLogger("Terminal")

/// A close the user asked for that is waiting on their confirmation because
/// the terminal still has a live process.
///
/// Main-actor isolated like everything that touches it (the state, the alert).
/// It cannot be `nonisolated`: it holds a `TerminalTabID`, whose `Equatable`
/// conformance is actor-isolated under Swift 6's global `@MainActor`, and a
/// nonisolated type may not use an isolated conformance.
struct PendingTerminalClose: Equatable, Identifiable {
  enum Target: Equatable {
    /// One pane of a split tab.
    case surface(UUID)
    /// The whole tab, i.e. every pane in it.
    case tab
  }

  let tabID: TerminalTabID
  let target: Target
  /// True when going through with this ends the tab — a tab close, or the
  /// tab's last remaining pane. Drives the wording: losing a pane is a much
  /// smaller deal than losing the session's terminal.
  let closesTab: Bool

  var id: String {
    switch target {
    case .surface(let surfaceID): "surface-\(surfaceID.uuidString)"
    case .tab: "tab-\(tabID.rawValue)"
    }
  }
}

@MainActor
@Observable
final class WorktreeTerminalState {
  struct SurfaceActivity: Equatable {
    let isVisible: Bool
    let isFocused: Bool
  }

  let tabManager: TerminalTabManager
  private let runtime: GhosttyRuntime
  @ObservationIgnored private let splitPreserveZoomOnNavigation: () -> Bool
  private let worktree: Worktree
  @ObservationIgnored
  @SharedReader private var repositorySettings: RepositorySettings
  private var trees: [TerminalTabID: SplitTree<GhosttySurfaceView>] = [:]
  private var surfaces: [UUID: GhosttySurfaceView] = [:]
  private var focusedSurfaceIdByTab: [TerminalTabID: UUID] = [:]
  private var tabIsRunningById: [TerminalTabID: Bool] = [:]
  var socketPath: String?
  private(set) var shouldHideTabBar = false
  private var blockingScripts: [TerminalTabID: BlockingScriptKind] = [:]
  /// Temp directories holding a tab's generated launch runner — blocking
  /// scripts always, agent launches only when the composed line was too
  /// long to type directly (see `maxDirectPtyInputBytes`). Removed when
  /// the tab closes.
  private var launchScriptDirectories: [TerminalTabID: URL] = [:]
  private var lastBlockingScriptTabByKind: [BlockingScriptKind: TerminalTabID] = [:]
  private var pendingSetupScript: Bool
  private var isEnsuringInitialTab = false
  @ObservationIgnored var pendingLayoutSnapshot: TerminalLayoutSnapshot?
  private var lastReportedTaskStatus: WorktreeTaskStatus?
  private var lastEmittedFocusSurfaceId: UUID?
  private var lastWindowIsKey: Bool?
  private var lastWindowIsVisible: Bool?
  var notifications: [WorktreeTerminalNotification] = []
  var notificationsEnabled = true
  @ObservationIgnored @Dependency(\.date.now) private var now
  private var recentHookBySurfaceID: [UUID: (text: String, recordedAt: Date)] = [:]
  /// Per-surface set of currently-busy agent PIDs. A surface can host
  /// multiple agents simultaneously (pi spawning codex as a sub-call on
  /// the same PTY), so the surface's busy bit is the union of all active
  /// PIDs — when codex emits its `active=false` hook, pi's still-active
  /// PID keeps the surface busy. Legacy hooks without a PID share a
  /// sentinel slot (`0`) so paired on/off calls still balance.
  private var busyPIDsBySurface: [UUID: Set<Int32>] = [:]
  /// The root surface each tab was created with — where Supacool typed the
  /// launch command. Hook events arriving from a DIFFERENT surface of the
  /// same tab come from a split pane, which is how the manager tells "the
  /// tab's own agent" apart from "an agent the user started in a split"
  /// (auto-adoption). Restored tabs record their layout's first leaf.
  private var creationSurfaceIDByTab: [TerminalTabID: UUID] = [:]
  #if DEBUG
    private var testSurfaceIDsByTab: [TerminalTabID: Set<UUID>] = [:]
    private var testBusySurfaceIDsByTab: [TerminalTabID: Set<UUID>] = [:]
  #endif
  var hasUnseenNotification: Bool {
    notifications.contains { !$0.isRead }
  }
  #if DEBUG
    var debugRecentHookCount: Int {
      recentHookBySurfaceID.count
    }
  #endif
  var isSelected: () -> Bool = { false }
  var onNotificationReceived: ((String, String) -> Void)?
  var onNotificationIndicatorChanged: (() -> Void)?
  var onTabCreated: (() -> Void)?
  /// Supacool: Ghostty's `new_tab` (⌘T) from the surface with this id. The
  /// manager returns true after adding a shell tab to the surface's
  /// *session*; a plain worktree tab is only created when nobody claims it —
  /// on the board such a tab belongs to no session, so no view ever shows it.
  var onNewTabRequested: ((UUID) -> Bool)?
  var onTabClosed: (() -> Void)?
  var onFocusChanged: ((UUID) -> Void)?
  var onTaskStatusChanged: ((WorktreeTaskStatus) -> Void)?
  var onBlockingScriptCompleted: ((BlockingScriptKind, Int?, TerminalTabID?) -> Void)?
  var onCommandPaletteToggle: (() -> Void)?
  var onSetupScriptConsumed: (() -> Void)?
  /// Fires when any input (keystroke, paste, programmatic `sendText`)
  /// reaches a tab's PTY. Supacool uses it to auto-unpark a session that
  /// the user is engaging with again and to optimistically mark submitted
  /// prompts as busy while waiting for agent hooks to catch up.
  var onInputObserved: ((TerminalTabID, String) -> Void)?
  /// Fires on "Pin Selection" in a surface's right-click menu with the tab,
  /// the surface and the selected text. Supacool stores it as a session note.
  var onSelectionPinned: ((TerminalTabID, UUID, String) -> Void)?
  /// Fires when the user explicitly closes a split surface whose process
  /// is still alive, and the host tab survives it. Supacool prunes the
  /// matching adopted pane terminal — closing a live pane is the explicit
  /// "I'm done with this agent" gesture. Process-exit closes and tab
  /// teardown do NOT fire this: those panes stay resumable.
  var onSurfaceClosed: ((TerminalTabID, UUID) -> Void)?

  /// A close the user asked for that we are holding until they confirm,
  /// because the terminal still has a live process. Presented by the view
  /// hosting the surfaces (`SingleSessionTerminalView`), which calls
  /// `confirmPendingTerminalClose` / `cancelPendingTerminalClose`.
  private(set) var pendingTerminalClose: PendingTerminalClose?
  /// Surfaces whose close the app itself ordered, so `handleCloseRequest` lets
  /// them through without asking. See `closeSurface(id:)`.
  private var preauthorizedCloseSurfaceIDs: Set<UUID> = []

  init(
    runtime: GhosttyRuntime,
    worktree: Worktree,
    runSetupScript: Bool = false,
    splitPreserveZoomOnNavigation: (() -> Bool)? = nil
  ) {
    self.runtime = runtime
    self.splitPreserveZoomOnNavigation = splitPreserveZoomOnNavigation ?? { runtime.splitPreserveZoomOnNavigation() }
    self.worktree = worktree
    self.pendingSetupScript = runSetupScript
    self.tabManager = TerminalTabManager()
    _repositorySettings = SharedReader(
      wrappedValue: RepositorySettings.default,
      .repositorySettings(worktree.repositoryRootURL)
    )
    // Pre-hide the tab bar before the first tab is created to
    // avoid a visible flash. updateShouldHideTabBar() handles
    // the steady state once tabs exist.
    @Shared(.settingsFile) var settingsFile
    self.shouldHideTabBar = settingsFile.global.hideSingleTabBar
  }

  var taskStatus: WorktreeTaskStatus {
    var hasBusyTab = trees.keys.contains(where: { isTabBusy($0) })
    #if DEBUG
      hasBusyTab = hasBusyTab || testBusySurfaceIDsByTab.keys.contains(where: { isTabBusy($0) })
    #endif
    return hasBusyTab ? .running : .idle
  }

  /// Whether the tab with the given ID is currently busy (agent running or
  /// long-running command in progress). Exposed for Supacool's Matrix Board
  /// classifier; used internally by `taskStatus`.
  func isTabBusy(_ tabId: TerminalTabID) -> Bool {
    #if DEBUG
      if testBusySurfaceIDsByTab[tabId]?.isEmpty == false { return true }
    #endif
    guard let tree = trees[tabId] else { return false }
    return tree.leaves().contains { surface in
      isRunningProgressState(surface.bridge.state.progressState)
        || surface.bridge.state.agentBusy
    }
  }

  /// Whether a tab tree exists for the given ID — regardless of busy
  /// status. Used by Supacool's Matrix Board to detect "detached"
  /// sessions whose tab no longer exists (e.g. after an app restart
  /// where PTYs don't survive).
  func containsTabTree(_ tabId: TerminalTabID) -> Bool {
    if trees[tabId] != nil { return true }
    #if DEBUG
      return testSurfaceIDsByTab[tabId]?.isEmpty == false
    #else
      return false
    #endif
  }

  func isBlockingScriptRunning(kind: BlockingScriptKind) -> Bool {
    blockingScripts.values.contains(kind)
  }

  private func updateShouldHideTabBar() {
    @Shared(.settingsFile) var settingsFile
    shouldHideTabBar =
      settingsFile.global.hideSingleTabBar
      && tabManager.tabs.count == 1
  }

  func refreshTabBarVisibility() {
    updateShouldHideTabBar()
  }

  func ensureInitialTab(focusing: Bool) {
    guard tabManager.tabs.isEmpty else { return }
    guard !isEnsuringInitialTab else { return }
    isEnsuringInitialTab = true

    if let snapshot = pendingLayoutSnapshot {
      pendingLayoutSnapshot = nil
      restoreFromSnapshot(snapshot, focusing: focusing)
      isEnsuringInitialTab = false
      return
    }

    Task {
      let setupScript: String?
      if pendingSetupScript {
        setupScript = repositorySettings.setupScript
      } else {
        setupScript = nil
      }
      await MainActor.run {
        if tabManager.tabs.isEmpty {
          _ = createTab(focusing: focusing, setupScript: setupScript)
        }
        isEnsuringInitialTab = false
      }
    }
  }

  @discardableResult
  func createTab(
    focusing: Bool = true,
    setupScript: String? = nil,
    initialInput: String? = nil,
    inheritingFromSurfaceId: UUID? = nil,
    tabID: UUID? = nil,
    /// Supacool: when non-nil, replaces Ghostty's default shell command
    /// for this tab. Used by remote SSH sessions to exec `ssh -tt … tmux
    /// new-session -A …` directly instead of dropping the user into a
    /// local shell first. Setup scripts + `initialInput` composition is
    /// bypassed when `command` is set — the caller owns the full
    /// invocation.
    command: String? = nil,
    /// Supacool: force the root surface UUID for command-backed remote
    /// sessions so hook payloads address the actual Ghostty surface.
    surfaceID: UUID? = nil
  ) -> TerminalTabID? {
    let context: ghostty_surface_context_e =
      tabManager.tabs.isEmpty
      ? GHOSTTY_SURFACE_CONTEXT_WINDOW
      : GHOSTTY_SURFACE_CONTEXT_TAB
    let resolvedInheritanceSurfaceId = inheritingFromSurfaceId ?? currentFocusedSurfaceId()
    let title = "\(worktree.name) \(nextTabIndex())"
    let setupInput = setupScriptInput(setupScript: setupScript)
    let commandInput = initialInput.flatMap { formatCommandInput($0) }
    let resolvedInput: String?
    switch (setupInput, commandInput) {
    case (nil, nil):
      resolvedInput = nil
    case (let setupInput?, nil):
      resolvedInput = setupInput
    case (nil, let commandInput?):
      resolvedInput = commandInput
    case (_?, _?):
      // Supacool fix: previously this was `setupInput + commandInput`
      // — two lines written to the pty as typed input. The shell
      // would dispatch line 1 (setup) and, while that subprocess
      // held stdin open (e.g. `go run ...`), the bytes of line 2
      // (the agent command) would be fed to THAT subprocess's
      // stdin instead of being queued for the shell — silently
      // dropping the agent launch.
      //
      // Chain both in a single compound command so the shell sees
      // exactly one dispatchable line: `bash -c '<setup>' && <cmd>`.
      // bash runs setup in a subshell; on success the outer shell
      // continues to the agent command. Setup scripts are
      // idempotent by convention, so re-running one under bash
      // rather than the tab's default zsh is safe.
      if let script = setupScript,
        let initialInput,
        let combined = composeSetupAndCommand(setupScript: script, command: initialInput)
      {
        resolvedInput = combined
      } else {
        resolvedInput = (setupInput ?? "") + (commandInput ?? "")
      }
    }
    let shouldConsumeSetupScript = pendingSetupScript && setupScript != nil
    if shouldConsumeSetupScript {
      pendingSetupScript = false
    }
    // Supacool: when a remote `command` is supplied the tab exec's that
    // verbatim (ssh → tmux). Setup scripts / `initialInput` are meaningless
    // for ssh tabs — the remote bootstrap owns the environment.
    let effectiveCommand: String?
    let effectiveInput: String?
    if let command {
      effectiveCommand = command
      effectiveInput = nil
    } else {
      effectiveCommand = nil
      effectiveInput = resolvedInput
    }
    // Ghostty types `initial_input` into the pty at surface spawn, before
    // the shell has switched the tty to raw mode. macOS caps a
    // canonical-mode line at 1024 bytes (MAX_CANON) and silently drops
    // the excess — including the terminating newline — so an oversized
    // launch line ends up stranded, truncated, at the shell prompt.
    // Route long lines through a self-executing wrapper file; the typed
    // line becomes a short runner path.
    var wrappedLaunch: WrappedInputLaunch?
    var typedInput = effectiveInput
    if let input = effectiveInput, input.utf8.count > maxDirectPtyInputBytes {
      do {
        wrappedLaunch = try makeWrappedInputLaunch(command: input)
        if let wrappedLaunch {
          typedInput = wrappedLaunch.commandInput
        }
      } catch {
        terminalStateLogger.warning(
          "Failed to wrap oversized launch input (\(input.utf8.count) bytes), sending directly: \(error)"
        )
      }
    }
    let tabId = createTab(
      TabCreation(
        title: title,
        icon: "terminal",
        isTitleLocked: false,
        command: effectiveCommand,
        initialInput: typedInput,
        transcriptInput: effectiveInput,
        focusing: focusing,
        inheritingFromSurfaceId: resolvedInheritanceSurfaceId,
        context: context,
        tabID: tabID,
        surfaceID: surfaceID,
      )
    )
    if let wrappedLaunch {
      if let tabId {
        launchScriptDirectories[tabId] = wrappedLaunch.directoryURL
      } else {
        cleanupLaunchScriptDirectory(at: wrappedLaunch.directoryURL)
      }
    }
    if shouldConsumeSetupScript, tabId != nil {
      onSetupScriptConsumed?()
    }
    return tabId
  }

  @discardableResult
  func stopRunScript() -> Bool {
    guard let tabId = blockingScripts.first(where: { $0.value == .run })?.key else { return false }
    closeTab(tabId)
    return true
  }

  @discardableResult
  func runBlockingScript(kind: BlockingScriptKind, _ script: String) -> TerminalTabID? {
    let launch: BlockingScriptLaunch
    do {
      guard let prepared = try blockingScriptLaunch(script) else { return nil }
      launch = prepared
    } catch {
      blockingScriptLogger.warning("Failed to prepare \(kind.tabTitle) for worktree \(worktree.id): \(error)")
      onBlockingScriptCompleted?(kind, 1, nil)
      return nil
    }
    // Close any previous tab of the same kind (active or lingering
    // from a completed/cancelled run). Clear tracking state first
    // so closeTab doesn't fire a premature completion callback.
    if let active = blockingScripts.first(where: { $0.value == kind })?.key {
      blockingScripts.removeValue(forKey: active)
      lastBlockingScriptTabByKind.removeValue(forKey: kind)
      closeTab(active)
    } else if let lingering = lastBlockingScriptTabByKind.removeValue(forKey: kind) {
      closeTab(lingering)
    }
    let tabId = createTab(
      TabCreation(
        title: kind.tabTitle,
        icon: kind.tabIcon,
        isTitleLocked: true,
        tintColor: kind.tabColor,
        command: defaultShellPath(),
        initialInput: launch.commandInput,
        focusing: true,
        inheritingFromSurfaceId: currentFocusedSurfaceId(),
        context: GHOSTTY_SURFACE_CONTEXT_TAB,
        tabID: nil,
        surfaceID: nil,
      )
    )
    guard let tabId else {
      cleanupLaunchScriptDirectory(at: launch.directoryURL)
      blockingScriptLogger.warning("Failed to create \(kind.tabTitle) tab for worktree \(worktree.id)")
      onBlockingScriptCompleted?(kind, 1, nil)
      return nil
    }
    blockingScripts[tabId] = kind
    launchScriptDirectories[tabId] = launch.directoryURL
    lastBlockingScriptTabByKind[kind] = tabId
    tabManager.updateDirty(tabId, isDirty: true)
    emitTaskStatusIfChanged()

    blockingScriptLogger.info("Started \(kind.tabTitle) for worktree \(worktree.id)")
    return tabId
  }

  private struct TabCreation: Equatable {
    let title: String
    let icon: String?
    let isTitleLocked: Bool
    var tintColor: TerminalTabTintColor?
    let command: String?
    let initialInput: String?
    /// What the transcript should record as the launch input when it
    /// differs from `initialInput` — i.e. when the typed line is a
    /// wrapper-runner path and the logical command lives in the file.
    var transcriptInput: String?
    let focusing: Bool
    let inheritingFromSurfaceId: UUID?
    let context: ghostty_surface_context_e
    let tabID: UUID?
    let surfaceID: UUID?
  }

  private func createTab(_ creation: TabCreation) -> TerminalTabID? {
    let tabId = tabManager.createTab(
      title: creation.title,
      icon: creation.icon,
      isTitleLocked: creation.isTitleLocked,
      tintColor: creation.tintColor,
      id: creation.tabID,
    )
    // Ghostty consumes `initial_input` in C-level surface init, bypassing
    // GhosttySurfaceView.sendText and therefore bridge.onInputTap. Log it
    // here so the transcript reflects the launch command — without this
    // the trace shows nothing at all when a hookless agent (pi, plain
    // shell) crashes before producing visible output. Prefer
    // `transcriptInput` (the logical command) over the typed line, which
    // may be just a wrapper-runner path.
    let transcriptText = creation.transcriptInput ?? creation.initialInput
    if let transcriptText, !transcriptText.isEmpty {
      TranscriptRecorder.shared.appendInput(tabID: tabId, text: transcriptText)
    }
    let tree = splitTree(
      for: tabId,
      inheritingFromSurfaceId: creation.inheritingFromSurfaceId,
      command: creation.command,
      initialInput: creation.initialInput,
      context: creation.context,
      surfaceID: creation.surfaceID,
    )
    tabIsRunningById[tabId] = false
    updateShouldHideTabBar()
    if creation.focusing, let surface = tree.root?.leftmostLeaf() {
      focusSurface(surface, in: tabId)
    }
    // `splitTree` installs `trees[tabId]` directly instead of going through
    // `updateTree`, so nothing has applied per-surface occlusion/focus for
    // this tab yet — the new tab's surface keeps whatever renderer and focus
    // state libghostty defaulted to, and the async `moveFocus` above is the
    // only thing pointing AppKit at it. Same failure mode as the `.newSplit`
    // path: a terminal that draws but ignores input.
    syncFocusIfNeeded()
    onTabCreated?()
    return tabId
  }

  func hasTab(_ tabId: TerminalTabID) -> Bool {
    tabManager.tabs.contains(where: { $0.id == tabId })
  }

  func hasSurface(_ surfaceId: UUID, in tabId: TerminalTabID) -> Bool {
    if let tree = trees[tabId], tree.find(id: surfaceId) != nil { return true }
    #if DEBUG
      return testSurfaceIDsByTab[tabId]?.contains(surfaceId) == true
    #else
      return false
    #endif
  }

  #if DEBUG
    @discardableResult
    func registerTestTab(tabID: UUID? = nil, surfaceID: UUID = UUID()) -> (tabId: TerminalTabID, surfaceID: UUID) {
      let tabId = tabManager.createTab(
        title: "\(worktree.name) \(nextTabIndex())",
        icon: "terminal",
        id: tabID,
      )
      tabIsRunningById[tabId] = false
      testSurfaceIDsByTab[tabId, default: []].insert(surfaceID)
      updateShouldHideTabBar()
      onTabCreated?()
      return (tabId, surfaceID)
    }

    /// Adds a second (third, …) test surface to an existing test tab, so
    /// tests can exercise split-tab behaviour — most importantly that
    /// per-surface reasoning (the stuck-busy watchdog) doesn't judge one
    /// pane by a sibling's screen.
    @discardableResult
    func registerTestSurface(in tabId: TerminalTabID, surfaceID: UUID = UUID()) -> UUID {
      testSurfaceIDsByTab[tabId, default: []].insert(surfaceID)
      return surfaceID
    }
  #endif

  func selectTab(_ tabId: TerminalTabID) {
    guard tabManager.tabs.contains(where: { $0.id == tabId }) else {
      terminalStateLogger.warning("selectTab: tab \(tabId.rawValue) not found in worktree \(worktree.id).")
      return
    }
    tabManager.selectTab(tabId)
    focusSurface(in: tabId)
    emitTaskStatusIfChanged()
  }

  /// Sets or clears the agent busy flag on a specific surface, scoped to
  /// the reporting agent's PID. Multiple agents can share a surface (pi
  /// spawning codex on the same PTY); the surface stays busy as long as
  /// any registered PID is busy. `pid == nil` uses a sentinel slot for
  /// legacy hooks so paired on/off calls without PID balance correctly.
  func setAgentBusy(surfaceID: UUID, tabID: TerminalTabID, pid: Int32? = nil, active: Bool) {
    guard let surface = surfaces[surfaceID] else {
      #if DEBUG
        if testSurfaceIDsByTab[tabID]?.contains(surfaceID) == true {
          if active {
            testBusySurfaceIDsByTab[tabID, default: []].insert(surfaceID)
          } else {
            testBusySurfaceIDsByTab[tabID]?.remove(surfaceID)
            if testBusySurfaceIDsByTab[tabID]?.isEmpty == true {
              testBusySurfaceIDsByTab.removeValue(forKey: tabID)
            }
          }
          tabManager.updateDirty(tabID, isDirty: isTabBusy(tabID))
          emitTaskStatusIfChanged()
          return
        }
      #endif
      terminalStateLogger.debug("Dropped busy update for unknown surface \(surfaceID) in worktree \(worktree.id)")
      return
    }
    let key = pid ?? 0
    if active {
      if busyPIDsBySurface[surfaceID]?.contains(key) != true {
        busyPIDsBySurface[surfaceID, default: []].insert(key)
      }
    } else if busyPIDsBySurface[surfaceID]?.contains(key) == true {
      busyPIDsBySurface[surfaceID]?.remove(key)
      if busyPIDsBySurface[surfaceID]?.isEmpty == true {
        busyPIDsBySurface.removeValue(forKey: surfaceID)
      }
    }
    let isBusy = busyPIDsBySurface[surfaceID]?.isEmpty == false
    if surface.bridge.state.agentBusy != isBusy {
      surface.bridge.state.agentBusy = isBusy
    }
    tabManager.updateDirty(tabID, isDirty: isTabBusy(tabID))
    emitTaskStatusIfChanged()
  }

  /// Fully clears the agent-busy latch for every surface in a tab,
  /// regardless of which PIDs set it. `setAgentBusy(active: false)` is
  /// per-PID and carries no effect for a caller that doesn't know the
  /// reporting PID; this is the all-PIDs reset used when an authoritative
  /// awaiting-input hook proves the agent has yielded its turn but no
  /// `busy == false` edge arrived. Claude's idle "waiting for input"
  /// notification doesn't always follow a `Stop` hook, which otherwise
  /// leaves the latch stuck on and pins the board card in "In Progress".
  /// Leaves `progressState` (OSC long-running-command progress) untouched
  /// — a genuinely-running command still reads busy via `isTabBusy`.
  func clearAgentBusy(tabID: TerminalTabID) {
    #if DEBUG
      testBusySurfaceIDsByTab.removeValue(forKey: tabID)
    #endif
    if let tree = trees[tabID] {
      for surface in tree.leaves() {
        busyPIDsBySurface.removeValue(forKey: surface.id)
        surface.bridge.state.agentBusy = false
      }
    }
    tabManager.updateDirty(tabID, isDirty: isTabBusy(tabID))
    emitTaskStatusIfChanged()
  }

  /// Single-surface variant of `clearAgentBusy(tabID:)`. Awaiting-input and
  /// Stop hooks identify the reporting surface, and with two agents split
  /// inside one tab a tab-wide reset would wipe the *sibling* agent's busy
  /// latch — its "working" state must survive another pane's yield.
  func clearAgentBusy(surfaceID: UUID, tabID: TerminalTabID) {
    #if DEBUG
      if testSurfaceIDsByTab[tabID]?.contains(surfaceID) == true {
        testBusySurfaceIDsByTab[tabID]?.remove(surfaceID)
        if testBusySurfaceIDsByTab[tabID]?.isEmpty == true {
          testBusySurfaceIDsByTab.removeValue(forKey: tabID)
        }
        tabManager.updateDirty(tabID, isDirty: isTabBusy(tabID))
        emitTaskStatusIfChanged()
        return
      }
    #endif
    busyPIDsBySurface.removeValue(forKey: surfaceID)
    surfaces[surfaceID]?.bridge.state.agentBusy = false
    tabManager.updateDirty(tabID, isDirty: isTabBusy(tabID))
    emitTaskStatusIfChanged()
  }

  /// Per-surface busy: the surface's agent-busy hook latch or a running
  /// OSC progress state. The pane-terminal mirror of `isTabBusy` — used to
  /// persist each adopted agent pane's own busy bit and to color its chip.
  func isSurfaceBusy(_ surfaceID: UUID) -> Bool {
    #if DEBUG
      if testBusySurfaceIDsByTab.values.contains(where: { $0.contains(surfaceID) }) {
        return true
      }
    #endif
    if busyPIDsBySurface[surfaceID]?.isEmpty == false { return true }
    guard let surface = surfaces[surfaceID] else { return false }
    return surface.bridge.state.agentBusy
      || isRunningProgressState(surface.bridge.state.progressState)
  }

  /// True when any surface in the tab has its agent-busy HOOK latch set —
  /// the authoritative "an agent in this tab is mid-turn" bit, excluding
  /// OSC progress-state (long-running shell commands). Used by activity
  /// classification so a working agent outranks a sibling pane's
  /// awaiting-input signal (working wins).
  func hasAgentBusyLatch(_ tabId: TerminalTabID) -> Bool {
    #if DEBUG
      if testBusySurfaceIDsByTab[tabId]?.isEmpty == false { return true }
    #endif
    guard let tree = trees[tabId] else { return false }
    return tree.leaves().contains { $0.bridge.state.agentBusy }
  }

  func focusSelectedTab() {
    guard let tabId = tabManager.selectedTabId else { return }
    focusSurface(in: tabId)
  }

  func focusAndInsertText(_ text: String) {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      terminalStateLogger.warning("focusAndInsertText: no focused surface")
      return
    }
    terminalStateLogger.info("focusAndInsertText: sending \(text.count) chars to surface \(focusedId)")
    surface.requestFocus()
    surface.sendText(text)
  }

  /// Reads the screen contents of the focused surface in the given tab.
  /// Default scope is `.active` (the last screenful — what the 1 s
  /// awaiting-input scan needs). Pass `.surface` to get the full
  /// scrollback included, used by the Supacool transcript recorder.
  /// Returns nil when the tab or focused surface is not found.
  func readScreenContents(
    tabID: TerminalTabID,
    scope: GhosttySurfaceBridge.ScreenReadScope = .active
  ) -> String? {
    guard let surfaceID = focusedSurfaceIdByTab[tabID],
      let surface = surfaces[surfaceID]
    else { return nil }
    return surface.bridge.readScreenContents(scope: scope)
  }

  /// Whether a live surface with this ID is registered in this worktree.
  /// Lets callers holding a surface-scoped identity (the stuck-busy
  /// watchdog's per-PID busy registrations) tell "that pane is gone" apart
  /// from "that pane read back empty" before deciding what a nil read means.
  func containsSurface(_ surfaceID: UUID) -> Bool {
    surfaces[surfaceID] != nil
  }

  /// Reads the screen contents of one specific surface, regardless of which
  /// pane in its tab currently has focus.
  ///
  /// Deliberately NOT `readScreenContents(tabID:)`: that one resolves through
  /// `focusedSurfaceIdByTab`, so in a split tab it answers about whichever
  /// pane the user last clicked. Any caller reasoning about a *particular*
  /// agent — one whose identity is a surface, not a tab — must ask about that
  /// surface or it will judge one pane by another pane's screen. See
  /// `WorktreeTerminalManager.reconcileStuckBusy`.
  ///
  /// Returns nil when the surface is not registered here.
  func readSurfaceContents(
    surfaceID: UUID,
    scope: GhosttySurfaceBridge.ScreenReadScope = .active
  ) -> String? {
    surfaces[surfaceID]?.bridge.readScreenContents(scope: scope)
  }

  /// The surface a *programmatic* read/write targets inside a tab: the
  /// first leaf of the tab's split tree — the pane the tab was created
  /// with, and therefore the one running the session's agent.
  ///
  /// Deliberately NOT the focused surface. Splitting a session tab and
  /// clicking into the new pane must not redirect the Auto-Observer's
  /// replies or PR auto-resume prompts into whatever second agent / shell
  /// the user happens to be working in — those are session-level features
  /// and always mean the session's first terminal.
  ///
  /// Falls back to the focused surface when no split tree is registered
  /// for the tab (test harnesses that inject surfaces directly).
  func primarySurface(tabID: TerminalTabID) -> GhosttySurfaceView? {
    if let firstLeaf = trees[tabID]?.leaves().first { return firstLeaf }
    return focusedSurfaceIdByTab[tabID].flatMap { surfaces[$0] }
  }

  /// Supacool "jump to pinned note": focus `surfaceID` (else the tab's
  /// primary surface), open the search overlay on `needle`, and select the
  /// newest match — Ghostty scrolls the viewport to a selected match.
  ///
  /// The overlay emits the `search:` binding itself, and Ghostty finds
  /// matches on its search thread, so the match is selected once the first
  /// total arrives. Returns false when the tab has no live surface.
  @discardableResult
  func revealText(_ needle: String, surfaceID: UUID?, tabID: TerminalTabID) -> Bool {
    let target: GhosttySurfaceView
    if let surfaceID, tabId(containing: surfaceID) == tabID, let surface = surfaces[surfaceID] {
      target = surface
    } else if let surface = primarySurface(tabID: tabID) {
      target = surface
    } else {
      return false
    }
    tabManager.selectTab(tabID)
    focusSurface(target, in: tabID)

    let search = target.bridge.state
    if search.searchNeedle == needle, let total = search.searchTotal, total > 0 {
      // Same search still open: step away and back so a viewport the user
      // scrolled since gets moved to the match again.
      target.performBindingAction("navigate_search:next")
      if total > 1 { target.performBindingAction("navigate_search:previous") }
      return true
    }
    search.searchNeedle = needle
    search.searchSelected = nil
    search.searchTotal = nil
    Task { @MainActor [weak target] in
      for _ in 0..<40 {
        try? await ContinuousClock().sleep(for: .milliseconds(75))
        guard let target, target.bridge.state.searchNeedle == needle else { return }
        if target.bridge.state.searchSelected != nil { return }
        if let total = target.bridge.state.searchTotal, total > 0 {
          // `next` with nothing selected picks the newest match.
          target.performBindingAction("navigate_search:next")
        }
      }
    }
    return true
  }

  /// Screen contents of the tab's primary surface — see
  /// `primarySurface(tabID:)` for why this is not the focused pane.
  /// Returns nil when the tab has no live surface.
  func readPrimarySurfaceContents(
    tabID: TerminalTabID,
    scope: GhosttySurfaceBridge.ScreenReadScope = .active
  ) -> String? {
    guard let surface = primarySurface(tabID: tabID) else { return nil }
    return surface.bridge.readScreenContents(scope: scope)
  }

  /// Returns the foreground PID of the focused surface in the given
  /// tab, or nil when the tab has no live surface. Used by Supacool's
  /// board-level memory indicator to map RSS subtrees back to the
  /// specific session that owns them.
  func foregroundPID(tabID: TerminalTabID) -> Int32? {
    guard let surfaceID = focusedSurfaceIdByTab[tabID],
      let surface = surfaces[surfaceID]
    else { return nil }
    return surface.bridge.foregroundPID
  }

  /// Sends raw text to the tab's primary surface without requiring focus —
  /// used by the Auto-Observer to inject responses without stealing
  /// keyboard focus from whatever the user is currently doing. Targets
  /// `primarySurface(tabID:)`, not the focused pane.
  func sendText(to tabID: TerminalTabID, text: String) {
    guard let surface = primarySurface(tabID: tabID) else {
      terminalStateLogger.warning("sendText(to:): no primary surface for tab \(tabID.rawValue)")
      return
    }
    terminalStateLogger.info("sendText(to:): sending \(text.count) chars to tab \(tabID.rawValue)")
    surface.bridge.sendText(text)
  }

  /// Sends text like `sendText(to:)` and then submits it with a synthesized
  /// Return key press. The Enter is a separate, slightly delayed key event:
  /// text goes through ghostty's bracketed-paste path, and agent TUIs treat a
  /// newline inside (or batched with) the paste as literal input — only a
  /// discrete later keypress reliably submits, same as a human pasting and
  /// then hitting Enter.
  func sendPrompt(to tabID: TerminalTabID, text: String) {
    guard let surface = primarySurface(tabID: tabID) else {
      terminalStateLogger.warning("sendPrompt(to:): no primary surface for tab \(tabID.rawValue)")
      return
    }
    let trimmed = text.hasSuffix("\n") ? String(text.dropLast()) : text
    terminalStateLogger.info(
      "sendPrompt(to:): sending \(trimmed.count) chars + Enter to tab \(tabID.rawValue)"
    )
    surface.bridge.sendText(trimmed)
    Task { [weak surface] in
      try? await Task.sleep(for: .milliseconds(Self.promptSubmitDelayMilliseconds))
      surface?.bridge.sendEnterKey()
    }
  }

  /// Gap between the pasted prompt and the synthesized Enter. Long enough for
  /// the TUI to finish ingesting the paste (so the Enter isn't coalesced into
  /// it), short enough to feel instantaneous.
  private static let promptSubmitDelayMilliseconds = 150

  func syncFocus(windowIsKey: Bool, windowIsVisible: Bool) {
    lastWindowIsKey = windowIsKey
    lastWindowIsVisible = windowIsVisible
    applySurfaceActivity()
  }

  /// Identity of the session view instance currently presenting this
  /// state's surfaces. Board↔session and session→session swaps overlap:
  /// SwiftUI fires the incoming view's `onAppear` (which resumes
  /// renderers) before the outgoing view's teardown (`onDisappear`, its
  /// window-observer detaching), so an unconditional pause from the dying
  /// instance would land *after* the resume and freeze the visible
  /// terminal — keys still reach the PTY but nothing repaints. Pauses are
  /// therefore honored only from the current claimant.
  private(set) var sessionViewToken: UUID?

  /// Called from a session view's `onAppear`. Returns the token the view
  /// must present to `releaseSessionView` on disappear.
  func claimSessionView() -> UUID {
    let token = UUID()
    sessionViewToken = token
    return token
  }

  /// Pause this state's renderers, but only if `token` is still the
  /// current claim — a stale token means another session view has taken
  /// over these surfaces since, and its resume must not be undone.
  func releaseSessionView(_ token: UUID) {
    guard sessionViewToken == token else { return }
    sessionViewToken = nil
    syncFocus(windowIsKey: false, windowIsVisible: false)
  }

  private func applySurfaceActivity() {
    let selectedTabId = tabManager.selectedTabId
    var surfaceToFocus: GhosttySurfaceView?
    for (tabId, tree) in trees {
      let focusedId = focusedSurfaceIdByTab[tabId]
      let isSelectedTab = (tabId == selectedTabId)
      let visibleSurfaceIDs = Set(tree.visibleLeaves().map(\.id))
      for surface in tree.leaves() {
        let activity = Self.surfaceActivity(
          isSurfaceVisibleInTree: visibleSurfaceIDs.contains(surface.id),
          isSelectedTab: isSelectedTab,
          windowIsVisible: lastWindowIsVisible == true,
          windowIsKey: lastWindowIsKey == true,
          focusedSurfaceID: focusedId,
          surfaceID: surface.id
        )
        surface.setOcclusion(activity.isVisible)
        surface.focusDidChange(activity.isFocused)
        if activity.isFocused {
          surfaceToFocus = surface
        }
      }
    }
    if let surfaceToFocus, surfaceToFocus.window?.firstResponder is GhosttySurfaceView {
      surfaceToFocus.window?.makeFirstResponder(surfaceToFocus)
    }
  }

  static func surfaceActivity(
    isSurfaceVisibleInTree: Bool = true,
    isSelectedTab: Bool,
    windowIsVisible: Bool,
    windowIsKey: Bool,
    focusedSurfaceID: UUID?,
    surfaceID: UUID
  ) -> SurfaceActivity {
    let isVisible = isSurfaceVisibleInTree && isSelectedTab && windowIsVisible
    let isFocused = isVisible && windowIsKey && focusedSurfaceID == surfaceID
    return SurfaceActivity(isVisible: isVisible, isFocused: isFocused)
  }

  @discardableResult
  func focusSurface(id: UUID) -> Bool {
    guard let tabId = tabId(containing: id),
      let surface = surfaces[id]
    else {
      terminalStateLogger.warning("focusSurface: surface \(id) not found in worktree \(worktree.id).")
      return false
    }
    tabManager.selectTab(tabId)
    focusSurface(surface, in: tabId)
    return true
  }

  @discardableResult
  func closeFocusedTab() -> Bool {
    guard let tabId = tabManager.selectedTabId else { return false }
    closeTab(tabId)
    return true
  }

  @discardableResult
  func closeFocusedSurface() -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      return false
    }
    surface.performBindingAction("close_surface")
    return true
  }

  @discardableResult
  /// Programmatic close of a specific pane — the ⌘E shell-split toggle and the
  /// `destroySurface` deeplink. Skips the live-process confirmation: the caller
  /// is not the user reaching for a close key (the deeplink runs its own
  /// confirmation, the toggle is a deliberate "collapse that pane"), and with
  /// no one watching for an alert the close would otherwise just never happen.
  /// The close still round-trips through Ghostty, so the authorization is
  /// recorded per surface and consumed by `handleCloseRequest`.
  func closeSurface(id surfaceID: UUID) -> Bool {
    guard let surface = surfaces[surfaceID] else {
      terminalStateLogger.warning(
        "closeSurface: surface \(surfaceID) not found. Known: \(surfaces.keys.map(\.uuidString))")
      return false
    }
    preauthorizedCloseSurfaceIDs.insert(surfaceID)
    surface.performBindingAction("close_surface")
    return true
  }

  @discardableResult
  func performBindingActionOnFocusedSurface(_ action: String) -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      return false
    }
    surface.performBindingAction(action)
    return true
  }

  @discardableResult
  func navigateSearchOnFocusedSurface(_ direction: GhosttySearchDirection) -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      return false
    }
    surface.navigateSearch(direction)
    return true
  }

  /// User-initiated tab close (Ghostty's `close_tab`, ⌘⌥W by default).
  /// Confirms first when any pane still has a live process. Programmatic
  /// teardown — park, remove, blocking-script cleanup — keeps calling
  /// `closeTab` directly: those paths have already asked, or are not the
  /// user's doing at all.
  func requestCloseTab(_ tabId: TerminalTabID) {
    let leaves = trees[tabId]?.leaves() ?? []
    guard leaves.contains(where: { $0.needsCloseConfirmation }) else {
      closeTab(tabId)
      return
    }
    pendingTerminalClose = PendingTerminalClose(tabID: tabId, target: .tab, closesTab: true)
  }

  /// Go through with the held close. The surface case passes
  /// `processAlive: true` because that is precisely why we stopped to ask —
  /// and it is what tells `onSurfaceClosed` this was a deliberate "I'm done
  /// with this agent" rather than a process that exited on its own.
  func confirmPendingTerminalClose() {
    guard let pending = pendingTerminalClose else { return }
    pendingTerminalClose = nil
    switch pending.target {
    case .surface(let surfaceID):
      guard let view = surfaces[surfaceID] else { return }
      performCloseRequest(for: view, processAlive: true)
    case .tab:
      closeTab(pending.tabID)
    }
  }

  func cancelPendingTerminalClose() {
    pendingTerminalClose = nil
  }

  func closeTab(_ tabId: TerminalTabID) {
    if pendingTerminalClose?.tabID == tabId {
      pendingTerminalClose = nil
    }
    let closedBlockingKind = blockingScripts.removeValue(forKey: tabId)
    cleanupLaunchScriptDirectory(for: tabId)
    // Clear lingering tab tracking for completed or non-blocking tabs.
    for (kind, tracked) in lastBlockingScriptTabByKind where tracked == tabId {
      lastBlockingScriptTabByKind.removeValue(forKey: kind)
    }
    removeTree(for: tabId)
    #if DEBUG
      testSurfaceIDsByTab.removeValue(forKey: tabId)
      testBusySurfaceIDsByTab.removeValue(forKey: tabId)
    #endif
    tabManager.closeTab(tabId)
    updateShouldHideTabBar()
    if let selected = tabManager.selectedTabId {
      focusSurface(in: selected)
    } else {
      lastEmittedFocusSurfaceId = nil
    }
    emitTaskStatusIfChanged()

    if let closedBlockingKind {
      blockingScriptLogger.info("\(closedBlockingKind.tabTitle) cancelled (tab closed)")
      onBlockingScriptCompleted?(closedBlockingKind, nil, nil)
    }
    onTabClosed?()
  }

  func closeOtherTabs(keeping tabId: TerminalTabID) {
    let ids = tabManager.tabs.map(\.id).filter { $0 != tabId }
    for id in ids {
      closeTab(id)
    }
  }

  func closeTabsToRight(of tabId: TerminalTabID) {
    guard let index = tabManager.tabs.firstIndex(where: { $0.id == tabId }) else { return }
    let ids = tabManager.tabs.dropFirst(index + 1).map(\.id)
    for id in ids {
      closeTab(id)
    }
  }

  func closeAllTabs() {
    let ids = tabManager.tabs.map(\.id)
    for id in ids {
      closeTab(id)
    }
  }

  func splitTree(
    for tabId: TerminalTabID,
    inheritingFromSurfaceId: UUID? = nil,
    command: String? = nil,
    initialInput: String? = nil,
    context: ghostty_surface_context_e = GHOSTTY_SURFACE_CONTEXT_TAB,
    surfaceID: UUID? = nil
  ) -> SplitTree<GhosttySurfaceView> {
    if let existing = trees[tabId] {
      return existing
    }
    let surface = createSurface(
      tabId: tabId,
      command: command,
      initialInput: initialInput,
      inheritingFromSurfaceId: inheritingFromSurfaceId,
      context: context,
      surfaceID: surfaceID,
    )
    let tree = SplitTree(view: surface)
    trees[tabId] = tree
    focusedSurfaceIdByTab[tabId] = surface.id
    creationSurfaceIDByTab[tabId] = surface.id
    return tree
  }

  /// The surface a tab was created with, or nil for tabs that predate the
  /// tracking (or DEBUG test tabs registered without one).
  func creationSurfaceID(for tabId: TerminalTabID) -> UUID? {
    creationSurfaceIDByTab[tabId]
  }

  #if DEBUG
    /// Test hook: mark a registered test surface as the tab's creation
    /// surface so resolution tests can distinguish root from pane hooks.
    func registerTestCreationSurface(_ surfaceID: UUID, tabID: TerminalTabID) {
      creationSurfaceIDByTab[tabID] = surfaceID
    }

    /// Test hook: add an extra surface to an existing test tab, emulating
    /// a split pane for hook-resolution and busy-latch tests.
    func registerTestSurface(_ surfaceID: UUID, tabID: TerminalTabID) {
      testSurfaceIDsByTab[tabID, default: []].insert(surfaceID)
    }
  #endif

  /// Split the focused surface in `tabId` by `direction`. The new surface
  /// inherits the working directory and environment from the source (i.e.
  /// it's a plain shell in the same worktree) — ghostty adds no extra
  /// initial input. Returns the new surface's UUID so callers can later
  /// address it (e.g. to close it). Returns `nil` if the tab has no
  /// focused surface or the split can't be inserted.
  @discardableResult
  func splitFocusedSurface(
    in tabId: TerminalTabID,
    direction: GhosttySplitAction.NewDirection,
    newSurfaceID: UUID? = nil
  ) -> UUID? {
    guard let focusedId = focusedSurfaceIdByTab[tabId] else { return nil }
    // A caller-chosen surface UUID lets multi-agent Resume recreate an
    // adopted pane under its persisted terminal id, so hook events
    // re-attach to the same SessionTerminal.
    let newID = newSurfaceID ?? UUID()
    let splitSucceeded = performSplitAction(.newSplit(direction: direction), for: focusedId, newSurfaceID: newID)
    return splitSucceeded ? newID : nil
  }

  /// Move a single-leaf tab's LIVE surface into `targetTab` as a split of
  /// its focused leaf, then dismantle the now-empty source tab's chrome
  /// WITHOUT closing the surface. Returns the moved surface's UUID.
  /// Supacool "convert tab → split pane". Multi-leaf source tabs are
  /// refused — moving a whole subtree is out of scope.
  func moveSingleLeafTab(
    _ sourceTab: TerminalTabID,
    intoTab targetTab: TerminalTabID,
    direction: GhosttySplitAction.NewDirection
  ) -> UUID? {
    guard sourceTab != targetTab,
      let sourceTree = trees[sourceTab],
      sourceTree.leaves().count == 1,
      let surface = sourceTree.leaves().first,
      let targetTree = trees[targetTab]
    else { return nil }
    let anchorID = focusedSurfaceIdByTab[targetTab] ?? targetTree.leaves().last?.id
    guard let anchorID, let anchor = surfaces[anchorID] else { return nil }
    do {
      let newTree = try targetTree.inserting(
        view: surface,
        at: anchor,
        direction: mapSplitDirection(direction)
      )
      updateTree(newTree, for: targetTab)
    } catch {
      terminalStateLogger.warning(
        "moveSingleLeafTab: failed to insert \(surface.id) into \(targetTab.rawValue): \(error)"
      )
      return nil
    }
    trees.removeValue(forKey: sourceTab)
    focusedSurfaceIdByTab.removeValue(forKey: sourceTab)
    tabIsRunningById.removeValue(forKey: sourceTab)
    creationSurfaceIDByTab.removeValue(forKey: sourceTab)
    tabManager.closeTab(sourceTab)
    updateShouldHideTabBar()
    selectTab(targetTab)
    focusSurface(surface, in: targetTab)
    return surface.id
  }

  /// Move a split pane's LIVE surface out into its own fresh tab (id ==
  /// the surface's UUID, so the session-terminal record keeps its
  /// identity). The source tab keeps its remaining leaves. Supacool
  /// "convert split pane → tab". Refused for a tab's last leaf.
  func moveSurfaceToNewTab(surfaceID: UUID, title: String) -> Bool {
    guard let surface = surfaces[surfaceID],
      let sourceTab = tabId(containing: surfaceID),
      let sourceTree = trees[sourceTab],
      sourceTree.leaves().count > 1,
      let node = sourceTree.find(id: surfaceID),
      // The new tab MUST carry the surface's UUID (hook resolution and the
      // session-terminal record hang off it) — bail instead of letting
      // createTab regenerate on a (theoretical) collision.
      !tabManager.tabs.contains(where: { $0.id.rawValue == surfaceID })
    else { return false }
    let remaining = sourceTree.removing(node)
    updateTree(remaining, for: sourceTab)
    if focusedSurfaceIdByTab[sourceTab] == surfaceID {
      focusedSurfaceIdByTab[sourceTab] = remaining.leaves().first?.id
    }
    let newTab = tabManager.createTab(
      title: title,
      icon: "terminal",
      id: surfaceID
    )
    trees[newTab] = SplitTree(view: surface)
    focusedSurfaceIdByTab[newTab] = surfaceID
    creationSurfaceIDByTab[newTab] = surfaceID
    tabIsRunningById[newTab] = false
    updateShouldHideTabBar()
    onTabCreated?()
    selectTab(newTab)
    return true
  }

  func performSplitAction(
    _ action: GhosttySplitAction,
    for surfaceId: UUID,
    newSurfaceID: UUID? = nil
  ) -> Bool {
    guard let tabId = tabId(containing: surfaceId), var tree = trees[tabId] else {
      return false
    }
    guard let targetNode = tree.find(id: surfaceId) else { return false }
    guard let targetSurface = surfaces[surfaceId] else { return false }

    switch action {
    case .newSplit(let direction):
      let newSurface = createSurface(
        tabId: tabId,
        initialInput: nil,
        inheritingFromSurfaceId: surfaceId,
        context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
        surfaceID: newSurfaceID,
      )
      do {
        let newTree = try tree.inserting(
          view: newSurface,
          at: targetSurface,
          direction: mapSplitDirection(direction)
        )
        updateTree(newTree, for: tabId)
        focusSurface(newSurface, in: tabId)
        // `updateTree` already ran `applySurfaceActivity`, but it did so
        // against the *previous* `focusedSurfaceIdByTab` — the new pane was
        // therefore told `focusDidChange(false)` and libghostty marked it
        // unfocused. `focusSurface` then only hands AppKit an async
        // `moveFocus`, which gives up when the pane hasn't been mounted into
        // a window yet (see `GhosttySurfaceView.moveFocus`). Lose that race —
        // routine under main-thread contention — and ⌘D leaves a split that
        // renders but ignores every keystroke, with nothing to re-sync it
        // until the user clicks the pane. Re-apply now that the focus
        // bookkeeping is correct, so ghostty's focus state never depends on
        // AppKit winning a timing race. Mirrors the `.gotoSplit` branch.
        syncFocusIfNeeded()
        return true
      } catch {
        terminalStateLogger.warning(
          "performSplitAction: failed to insert split for surface \(surfaceId) in tab \(tabId.rawValue): \(error)")
        newSurface.closeSurface()
        surfaces.removeValue(forKey: newSurface.id)
        return false
      }

    case .gotoSplit(let direction):
      let focusDirection = mapFocusDirection(direction)
      guard let nextSurface = tree.focusTarget(for: focusDirection, from: targetNode) else {
        return false
      }
      if tree.zoomed != nil {
        if splitPreserveZoomOnNavigation() {
          let nextNode = tree.root?.node(view: nextSurface)
          tree = tree.settingZoomed(nextNode)
        } else {
          tree = tree.settingZoomed(nil)
        }
        updateTree(tree, for: tabId)
      }
      focusSurface(nextSurface, in: tabId)
      syncFocusIfNeeded()
      return true

    case .resizeSplit(let direction, let amount):
      let spatialDirection = mapResizeDirection(direction)
      do {
        let newTree = try tree.resizing(
          node: targetNode,
          by: amount,
          in: spatialDirection,
          with: CGRect(origin: .zero, size: tree.viewBounds())
        )
        updateTree(newTree, for: tabId)
        return true
      } catch {
        return false
      }

    case .equalizeSplits:
      updateTree(tree.equalized(), for: tabId)
      return true

    case .toggleSplitZoom:
      guard tree.isSplit else { return false }
      let newZoomed = (tree.zoomed == targetNode) ? nil : targetNode
      updateTree(tree.settingZoomed(newZoomed), for: tabId)
      focusSurface(targetSurface, in: tabId)
      return true
    }
  }

  func performSplitOperation(_ operation: TerminalSplitTreeView.Operation, in tabId: TerminalTabID) {
    guard var tree = trees[tabId] else { return }

    switch operation {
    case .resize(let node, let ratio):
      let resizedNode = node.resizing(to: ratio)
      do {
        tree = try tree.replacing(node: node, with: resizedNode)
        updateTree(tree, for: tabId)
      } catch {
        return
      }

    case .drop(let payloadId, let destinationId, let zone):
      guard let payload = surfaces[payloadId] else { return }
      guard let destination = surfaces[destinationId] else { return }
      if payload === destination { return }
      guard let sourceNode = tree.root?.node(view: payload) else { return }
      let treeWithoutSource = tree.removing(sourceNode)
      if treeWithoutSource.isEmpty { return }
      do {
        let newTree = try treeWithoutSource.inserting(
          view: payload,
          at: destination,
          direction: mapDropZone(zone)
        )
        updateTree(newTree, for: tabId)
        focusSurface(payload, in: tabId)
      } catch {
        return
      }

    case .equalize:
      updateTree(tree.equalized(), for: tabId)
    }
  }

  func setAllSurfacesOccluded() {
    // The sidebar-era "selected worktree" no longer says what is on screen: a
    // background selection change must not pause the session view showing
    // this state (frozen terminal, keys still reach the PTY). That view
    // pauses its surfaces itself in `releaseSessionView`.
    guard sessionViewToken == nil else { return }
    for surface in surfaces.values {
      surface.setOcclusion(false)
      surface.focusDidChange(false)
    }
  }

  func closeAllSurfaces() {
    for surface in surfaces.values {
      surface.closeSurface()
    }
    cleanupLaunchScriptDirectories()
    surfaces.removeAll()
    trees.removeAll()
    focusedSurfaceIdByTab.removeAll()
    tabIsRunningById.removeAll()
    creationSurfaceIDByTab.removeAll()
    #if DEBUG
      testSurfaceIDsByTab.removeAll()
      testBusySurfaceIDsByTab.removeAll()
    #endif
    // Agent busy state lives on GhosttySurfaceState and is cleaned up
    // when surfaces are removed.
    let pendingKinds = Set(blockingScripts.values)
    blockingScripts.removeAll()
    lastBlockingScriptTabByKind.removeAll()

    for kind in pendingKinds {
      onBlockingScriptCompleted?(kind, nil, nil)
    }
    tabManager.closeAll()
  }

  func setNotificationsEnabled(_ enabled: Bool) {
    notificationsEnabled = enabled
    if !enabled {
      markAllNotificationsRead()
    }
  }

  func clearNotificationIndicator() {
    markAllNotificationsRead()
  }

  func markAllNotificationsRead() {
    let previousHasUnseen = hasUnseenNotification
    for index in notifications.indices {
      notifications[index].isRead = true
    }
    emitNotificationIndicatorIfNeeded(previousHasUnseen: previousHasUnseen)
  }

  func markNotificationsRead(forSurfaceID surfaceID: UUID) {
    let previousHasUnseen = hasUnseenNotification
    for index in notifications.indices where notifications[index].surfaceId == surfaceID {
      notifications[index].isRead = true
    }
    emitNotificationIndicatorIfNeeded(previousHasUnseen: previousHasUnseen)
  }

  func dismissNotification(_ notificationID: WorktreeTerminalNotification.ID) {
    let previousHasUnseen = hasUnseenNotification
    notifications.removeAll { $0.id == notificationID }
    emitNotificationIndicatorIfNeeded(previousHasUnseen: previousHasUnseen)
  }

  func dismissAllNotifications() {
    let previousHasUnseen = hasUnseenNotification
    notifications.removeAll()
    emitNotificationIndicatorIfNeeded(previousHasUnseen: previousHasUnseen)
  }

  // MARK: - Layout Snapshot

  func captureLayoutSnapshot() -> TerminalLayoutSnapshot? {
    guard !tabManager.tabs.isEmpty else { return nil }
    var tabSnapshots: [TerminalLayoutSnapshot.TabSnapshot] = []
    for tab in tabManager.tabs {
      guard let tree = trees[tab.id], let root = tree.root else {
        layoutLogger.warning("Skipping tab \(tab.id.rawValue) during snapshot capture (no tree)")
        continue
      }
      let layout = captureLayoutNode(root)
      let leaves = root.leaves()
      let focusedId = focusedSurfaceIdByTab[tab.id]
      let focusedLeafIndex =
        focusedId.flatMap { id in
          leaves.firstIndex(where: { $0.id == id })
        } ?? 0
      // Detect blocking-script tabs by their locked title or tint color and normalize to default state.
      let isBlockingScriptTab = tab.isTitleLocked || tab.tintColor != nil
      tabSnapshots.append(
        TerminalLayoutSnapshot.TabSnapshot(
          id: tab.id.rawValue,
          title: tab.title,
          icon: isBlockingScriptTab ? nil : tab.icon,
          tintColor: isBlockingScriptTab ? nil : tab.tintColor,
          layout: layout,
          focusedLeafIndex: focusedLeafIndex,
        )
      )
    }
    guard !tabSnapshots.isEmpty else { return nil }
    let selectedIndex =
      tabManager.selectedTabId.flatMap { id in
        tabManager.tabs.firstIndex(where: { $0.id == id })
      } ?? 0
    return TerminalLayoutSnapshot(tabs: tabSnapshots, selectedTabIndex: selectedIndex)
  }

  private func captureLayoutNode(
    _ node: SplitTree<GhosttySurfaceView>.Node
  ) -> TerminalLayoutSnapshot.LayoutNode {
    switch node {
    case .leaf(let view):
      return .leaf(
        TerminalLayoutSnapshot.SurfaceSnapshot(id: view.id, workingDirectory: view.bridge.state.pwd)
      )
    case .split(let split):
      let direction: SplitDirection =
        switch split.direction {
        case .horizontal: .horizontal
        case .vertical: .vertical
        }
      return .split(
        TerminalLayoutSnapshot.SplitSnapshot(
          direction: direction,
          ratio: split.ratio,
          left: captureLayoutNode(split.left),
          right: captureLayoutNode(split.right)
        )
      )
    }
  }

  @discardableResult
  func restoreTabLayout(
    _ tabSnapshot: TerminalLayoutSnapshot.TabSnapshot,
    focusing: Bool
  ) -> Bool {
    pendingLayoutSnapshot = nil
    pendingSetupScript = false

    if let id = tabSnapshot.id {
      let tabID = TerminalTabID(rawValue: id)
      if tabManager.tabs.contains(where: { $0.id == tabID }) {
        tabManager.selectTab(tabID)
        if focusing {
          focusSurface(in: tabID)
        }
        return true
      }
    }

    let context: ghostty_surface_context_e =
      tabManager.tabs.isEmpty ? GHOSTTY_SURFACE_CONTEXT_WINDOW : GHOSTTY_SURFACE_CONTEXT_TAB
    guard let tabID = restoreTab(from: tabSnapshot, context: context) else { return false }
    tabManager.selectTab(tabID)
    if focusing {
      focusSurface(in: tabID)
    }
    return true
  }

  private func restoreFromSnapshot(_ snapshot: TerminalLayoutSnapshot, focusing: Bool) {
    guard !snapshot.tabs.isEmpty else {
      layoutLogger.warning("Attempted to restore empty layout snapshot, skipping restoration.")
      return
    }

    // Skip setup script when restoring a saved layout.
    pendingSetupScript = false

    var restoredTabIDs: [TerminalTabID] = []
    for (index, tabSnapshot) in snapshot.tabs.enumerated() {
      let context: ghostty_surface_context_e =
        index == 0 && tabManager.tabs.isEmpty
        ? GHOSTTY_SURFACE_CONTEXT_WINDOW
        : GHOSTTY_SURFACE_CONTEXT_TAB
      if let tabID = restoreTab(from: tabSnapshot, context: context) {
        restoredTabIDs.append(tabID)
      }
    }

    // Select the correct restored tab.
    let selectedIndex = max(0, min(snapshot.selectedTabIndex, restoredTabIDs.count - 1))
    if selectedIndex < restoredTabIDs.count {
      let selectedTabID = restoredTabIDs[selectedIndex]
      tabManager.selectTab(selectedTabID)
      if focusing {
        focusSurface(in: selectedTabID)
      }
    }
  }

  private func restoreTab(
    from tabSnapshot: TerminalLayoutSnapshot.TabSnapshot,
    context: ghostty_surface_context_e
  ) -> TerminalTabID? {
    if let id = tabSnapshot.id,
      tabManager.tabs.contains(where: { $0.id == TerminalTabID(rawValue: id) })
    {
      layoutLogger.warning("Skipping duplicate restored tab ID \(id).")
      return nil
    }

    let firstLeafPwd = tabSnapshot.layout.firstLeaf.workingDirectory
    let workingDir = firstLeafPwd.flatMap { URL(filePath: $0, directoryHint: .isDirectory) }
    let tabId = tabManager.createTab(
      title: tabSnapshot.title,
      icon: tabSnapshot.icon,
      isTitleLocked: false,
      tintColor: tabSnapshot.tintColor,
      id: tabSnapshot.id,
    )
    let surface = createSurface(
      tabId: tabId,
      initialInput: nil,
      workingDirectoryOverride: workingDir,
      inheritingFromSurfaceId: nil,
      context: context,
      surfaceID: tabSnapshot.layout.firstLeaf.id,
    )
    let tree = SplitTree(view: surface)
    trees[tabId] = tree
    focusedSurfaceIdByTab[tabId] = surface.id
    creationSurfaceIDByTab[tabId] = surface.id
    tabIsRunningById[tabId] = false

    // Recursively restore splits.
    restoreLayoutNode(tabSnapshot.layout, anchor: surface, tabId: tabId)

    // Log if partial restoration produced fewer panes than expected.
    let leaves = trees[tabId]?.root?.leaves() ?? []
    let expectedLeaves = tabSnapshot.layout.leafCount
    if leaves.count != expectedLeaves {
      layoutLogger.warning(
        "Partial restore for tab '\(tabSnapshot.title)': expected \(expectedLeaves) panes, got \(leaves.count)"
      )
    }

    // Focus the correct leaf.
    let focusedIndex = max(0, min(tabSnapshot.focusedLeafIndex, leaves.count - 1))
    if focusedIndex < leaves.count {
      focusedSurfaceIdByTab[tabId] = leaves[focusedIndex].id
    }

    onTabCreated?()
    return tabId
  }

  private func restoreLayoutNode(
    _ node: TerminalLayoutSnapshot.LayoutNode,
    anchor: GhosttySurfaceView,
    tabId: TerminalTabID
  ) {
    guard case .split(let split) = node else { return }

    // Create the right child by splitting the anchor.
    let rightPwd = split.right.firstLeaf.workingDirectory
    let rightWorkingDir = rightPwd.flatMap { URL(filePath: $0, directoryHint: .isDirectory) }
    let direction: SplitTree<GhosttySurfaceView>.NewDirection =
      split.direction == .horizontal ? .right : .down

    guard
      let newSurface = createRestorationSplit(
        at: anchor,
        direction: direction,
        ratio: split.ratio,
        workingDirectory: rightWorkingDir,
        tabId: tabId,
        surfaceID: split.right.firstLeaf.id,
      )
    else {
      layoutLogger.warning("Skipping subtree restoration for tab \(tabId.rawValue)")
      return
    }

    // Recurse into left and right subtrees.
    restoreLayoutNode(split.left, anchor: anchor, tabId: tabId)
    restoreLayoutNode(split.right, anchor: newSurface, tabId: tabId)
  }

  private func createRestorationSplit(
    at anchor: GhosttySurfaceView,
    direction: SplitTree<GhosttySurfaceView>.NewDirection,
    ratio: Double,
    workingDirectory: URL?,
    tabId: TerminalTabID,
    surfaceID: UUID? = nil
  ) -> GhosttySurfaceView? {
    guard var tree = trees[tabId] else { return nil }
    let newSurface = createSurface(
      tabId: tabId,
      initialInput: nil,
      workingDirectoryOverride: workingDirectory,
      inheritingFromSurfaceId: anchor.id,
      context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
      surfaceID: surfaceID,
    )
    do {
      tree = try tree.inserting(view: newSurface, at: anchor, direction: direction, ratio: ratio)
      trees[tabId] = tree
      return newSurface
    } catch {
      layoutLogger.warning("Failed to restore split for tab \(tabId.rawValue): \(error)")
      newSurface.closeSurface()
      surfaces.removeValue(forKey: newSurface.id)
      return nil
    }
  }

  func needsSetupScript() -> Bool {
    pendingSetupScript
  }

  func enableSetupScriptIfNeeded() {
    if pendingSetupScript {
      return
    }
    if tabManager.tabs.isEmpty {
      pendingSetupScript = true
    }
  }

  private func setupScriptInput(setupScript: String?) -> String? {
    guard pendingSetupScript, let script = setupScript else { return nil }
    return formatCommandInput(script)
  }

  private func formatCommandInput(_ script: String) -> String? {
    makeCommandInput(script: script)
  }

  private func cleanupLaunchScriptDirectory(for tabId: TerminalTabID) {
    guard let directoryURL = launchScriptDirectories.removeValue(forKey: tabId) else { return }
    cleanupLaunchScriptDirectory(at: directoryURL)
  }

  private func cleanupLaunchScriptDirectories() {
    let directoryURLs = launchScriptDirectories.values
    launchScriptDirectories.removeAll()
    for directoryURL in directoryURLs {
      cleanupLaunchScriptDirectory(at: directoryURL)
    }
  }

  private func cleanupLaunchScriptDirectory(at directoryURL: URL) {
    do {
      try FileManager.default.removeItem(at: directoryURL)
    } catch {
      blockingScriptLogger.warning(
        "Failed to remove launch script directory \(directoryURL.path(percentEncoded: false)): \(error)"
      )
    }
  }

  // The typed command stays shell-portable by invoking a generated wrapper file
  // that reads the shell path from a sibling file and launches the user script,
  // rather than serializing it into a shell-escaped `-c` string.
  private func blockingScriptLaunch(_ script: String) throws -> BlockingScriptLaunch? {
    try makeBlockingScriptLaunch(
      script: script,
      shellPath: defaultShellPath()
    )
  }

  // Fires when the blocking command finishes. The shell stays alive
  // so the user can inspect output. Completion is reported here for
  // all exit codes. `handleBlockingScriptChildExited` covers the
  // separate case where the shell exits before the command finishes.
  private func handleBlockingScriptCommandFinished(tabId: TerminalTabID, exitCode: Int?) {
    guard let kind = blockingScripts.removeValue(forKey: tabId) else { return }
    blockingScriptLogger.info("\(kind.tabTitle) finished with exit code \(exitCode.map(String.init) ?? "nil")")
    completeBlockingScript(kind, tabId: tabId, exitCode: exitCode, reportedTabId: tabId)
  }

  // Fires when the shell process exits on its own (e.g. user types
  // exit or presses Ctrl+D). If the command already finished, this
  // is a no-op because `blockingScripts[tabId]` was cleared in
  // `handleBlockingScriptCommandFinished`. Otherwise the script was
  // interrupted before completing, so we treat it as cancellation.
  private func handleBlockingScriptChildExited(tabId: TerminalTabID, exitCode: UInt32) {
    guard let kind = blockingScripts.removeValue(forKey: tabId) else { return }
    blockingScriptLogger.info("\(kind.tabTitle) cancelled (shell exited before command finished)")
    completeBlockingScript(kind, tabId: tabId, exitCode: nil, reportedTabId: nil)
  }

  // Unlocks the tab and asynchronously fires the completion callback,
  // unless a new script of the same kind has already started.
  private func completeBlockingScript(
    _ kind: BlockingScriptKind,
    tabId: TerminalTabID,
    exitCode: Int?,
    reportedTabId: TerminalTabID?
  ) {
    tabManager.unlockAndUpdateTitle(tabId, title: "\(worktree.name) \(nextTabIndex())")
    tabManager.updateDirty(tabId, isDirty: isTabBusy(tabId))
    emitTaskStatusIfChanged()

    Task { @MainActor [weak self] in
      guard let self else {
        blockingScriptLogger.debug("\(kind.tabTitle) completion dropped (state deallocated)")
        return
      }
      guard !self.blockingScripts.values.contains(kind) else {
        blockingScriptLogger.info("\(kind.tabTitle) completion superseded by new script of same kind")
        return
      }
      self.onBlockingScriptCompleted?(kind, exitCode, reportedTabId)
    }
  }

  private func surfaceEnvironment(tabId: TerminalTabID, surfaceID: UUID) -> [String: String] {
    var env = worktree.scriptEnvironment
    let percentEncodingSet = CharacterSet.urlPathAllowed.subtracting(.init(charactersIn: "/"))
    let repoPath = worktree.repositoryRootURL.path(percentEncoded: false)
    env["SUPACOOL_REPO_ID"] = percentEncode(repoPath, allowedCharacters: percentEncodingSet, label: "SUPACOOL_REPO_ID")
    env["SUPACOOL_WORKTREE_ID"] = percentEncode(
      worktree.id, allowedCharacters: percentEncodingSet, label: "SUPACOOL_WORKTREE_ID")
    env["SUPACOOL_TAB_ID"] = tabId.rawValue.uuidString
    env["SUPACOOL_SURFACE_ID"] = surfaceID.uuidString
    // Plain (non-percent-encoded) filesystem paths. Setup scripts and
    // user tooling need the raw paths to `cd` into, not the encoded
    // socket identifiers above. Supacool addition — existing
    // `*_ID` vars are kept unchanged for downstream deeplink handlers.
    env["SUPACOOL_REPO_ROOT"] = repoPath
    env["SUPACOOL_WORKTREE_ROOT"] = worktree.workingDirectory.path(percentEncoded: false)
    if let socketPath {
      env["SUPACOOL_SOCKET_PATH"] = socketPath
    }
    return env
  }

  private func percentEncode(_ value: String, allowedCharacters: CharacterSet, label: String) -> String {
    guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowedCharacters) else {
      terminalStateLogger.warning(
        "Failed to percent-encode \(label): \(value). Downstream deeplinks using this value may be malformed.")
      return value
    }
    return encoded
  }

  private func resolvedSurfaceID(requested: UUID?) -> UUID {
    guard let requested else { return UUID() }
    if surfaces[requested] != nil {
      terminalStateLogger.warning("Duplicate surface ID \(requested), generating a new one.")
      return UUID()
    }
    return requested
  }

  private func createSurface(
    tabId: TerminalTabID,
    command: String? = nil,
    initialInput: String?,
    workingDirectoryOverride: URL? = nil,
    inheritingFromSurfaceId: UUID?,
    context: ghostty_surface_context_e,
    surfaceID: UUID? = nil
  ) -> GhosttySurfaceView {
    let surfaceID = resolvedSurfaceID(requested: surfaceID)
    terminalStateLogger.info("createSurface: resolved=\(surfaceID)")
    let inherited = inheritedSurfaceConfig(fromSurfaceId: inheritingFromSurfaceId, context: context)
    let view = GhosttySurfaceView(
      id: surfaceID,
      runtime: runtime,
      workingDirectory: workingDirectoryOverride ?? inherited.workingDirectory ?? worktree.workingDirectory,
      command: command,
      initialInput: initialInput,
      environmentVariables: surfaceEnvironment(tabId: tabId, surfaceID: surfaceID),
      fontSize: inherited.fontSize,
      context: context
    )
    view.bridge.onTitleChange = { [weak self, weak view] title in
      guard let self, let view else { return }
      if self.focusedSurfaceIdByTab[tabId] == view.id {
        self.tabManager.updateTitle(tabId, title: title)
      }
    }
    view.bridge.onSplitAction = { [weak self, weak view] action in
      guard let self, let view else { return false }
      return self.performSplitAction(action, for: view.id)
    }
    view.bridge.onNewTab = { [weak self, weak view] in
      guard let self, let view else { return false }
      if self.onNewTabRequested?(view.id) == true { return true }
      return self.createTab(inheritingFromSurfaceId: view.id) != nil
    }
    view.bridge.onCloseTab = { [weak self] _ in
      guard let self else { return false }
      self.requestCloseTab(tabId)
      return true
    }
    view.bridge.onGotoTab = { [weak self] target in
      guard let self else { return false }
      return self.handleGotoTabRequest(target)
    }
    view.bridge.onCommandPaletteToggle = { [weak self] in
      guard let self else { return false }
      self.onCommandPaletteToggle?()
      return true
    }
    view.bridge.onProgressReport = { [weak self] _ in
      guard let self else { return }
      self.updateRunningState(for: tabId)
    }
    view.bridge.onCommandFinished = { [weak self] exitCode in
      guard let self else { return }
      self.handleBlockingScriptCommandFinished(tabId: tabId, exitCode: exitCode)
    }
    view.bridge.onChildExited = { [weak self] exitCode in
      guard let self else { return }
      self.handleBlockingScriptChildExited(tabId: tabId, exitCode: exitCode)
    }
    view.bridge.onDesktopNotification = { [weak self, weak view] title, body in
      guard let self, let view else { return }
      self.appendNotification(title: title, body: body, surfaceId: view.id)
    }
    // Supacool transcript recorder — capture every byte the user sends to
    // the PTY. Skip while secureInput is on so passwords typed at sudo /
    // SSH prompts never land in the transcript file. The unpark callback
    // is fired regardless: re-engaging with a parked session via input
    // (even a sudo password) should still bring the card back.
    view.bridge.onInputTap = { [weak self, weak view] text in
      self?.onInputObserved?(tabId, text)
      guard let view, view.bridge.state.secureInput != GHOSTTY_SECURE_INPUT_ON else { return }
      TranscriptRecorder.shared.appendInput(tabID: tabId, text: text)
    }
    view.bridge.onInputSubmitted = { [weak self] in
      self?.onInputObserved?(tabId, "\r")
    }
    view.bridge.onPinSelection = { [weak self] text in
      self?.onSelectionPinned?(tabId, surfaceID, text)
    }
    view.bridge.onCloseRequest = { [weak self, weak view] processAlive in
      guard let self, let view else { return }
      self.handleCloseRequest(for: view, processAlive: processAlive)
    }
    view.onFocusChange = { [weak self, weak view] focused in
      guard let self, let view, focused else { return }
      self.recordActiveSurface(view, in: tabId)
      self.emitTaskStatusIfChanged()
    }
    surfaces[view.id] = view
    return view
  }

  private struct InheritedSurfaceConfig: Equatable {
    let workingDirectory: URL?
    let fontSize: Float32?
  }

  private func inheritedSurfaceConfig(
    fromSurfaceId surfaceId: UUID?,
    context: ghostty_surface_context_e
  ) -> InheritedSurfaceConfig {
    guard let surfaceId,
      let view = surfaces[surfaceId],
      let sourceSurface = view.surface
    else {
      return InheritedSurfaceConfig(workingDirectory: nil, fontSize: nil)
    }

    let inherited = ghostty_surface_inherited_config(sourceSurface, context)
    let fontSize = inherited.font_size == 0 ? nil : inherited.font_size
    let workingDirectory = inherited.working_directory.flatMap { ptr -> URL? in
      let path = String(cString: ptr)
      if path.isEmpty {
        return nil
      }
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return InheritedSurfaceConfig(workingDirectory: workingDirectory, fontSize: fontSize)
  }

  private func currentFocusedSurfaceId() -> UUID? {
    guard let selectedTabId = tabManager.selectedTabId else { return nil }
    return focusedSurfaceIdByTab[selectedTabId]
  }

  private func updateTabTitle(for tabId: TerminalTabID) {
    guard let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId],
      let title = surface.bridge.state.title
    else { return }
    tabManager.updateTitle(tabId, title: title)
  }

  private func focusSurface(in tabId: TerminalTabID) {
    if let focusedId = focusedSurfaceIdByTab[tabId], let surface = surfaces[focusedId] {
      focusSurface(surface, in: tabId)
      return
    }
    let tree = splitTree(for: tabId)
    if let surface = tree.visibleLeaves().first {
      focusSurface(surface, in: tabId)
    }
  }

  private func focusSurface(_ surface: GhosttySurfaceView, in tabId: TerminalTabID) {
    let previousSurface = focusedSurfaceIdByTab[tabId].flatMap { surfaces[$0] }
    recordActiveSurface(surface, in: tabId)
    guard tabId == tabManager.selectedTabId else { return }
    let fromSurface = (previousSurface === surface) ? nil : previousSurface
    GhosttySurfaceView.moveFocus(to: surface, from: fromSurface)
  }

  // Single choke point for mutating the "active pane" of a tab. Reached both
  // from explicit focus paths (programmatic focus, split navigation, zoom)
  // and from AppKit responder changes when the user clicks a pane.
  private func recordActiveSurface(_ surface: GhosttySurfaceView, in tabId: TerminalTabID) {
    focusedSurfaceIdByTab[tabId] = surface.id
    markNotificationsRead(forSurfaceID: surface.id)
    updateTabTitle(for: tabId)
    emitFocusChangedIfNeeded(surface.id)
  }

  // Single source of truth for the tab's active pane so the overlay renderer
  // can't drift across surfaces.
  func activeSurfaceID(for tabId: TerminalTabID) -> UUID? {
    focusedSurfaceIdByTab[tabId]
  }

  /// Current PWD for the tab's active pane. Supacool's full-screen
  /// header uses this so branch/status chips follow the actual terminal
  /// the user is looking at, not just the session's original worktree.
  func activeWorkingDirectory(for tabId: TerminalTabID) -> URL? {
    let focusedPWD = focusedSurfaceIdByTab[tabId].flatMap { surfaceID in
      surfaces[surfaceID]?.bridge.state.pwd
    }
    let fallbackPWD = trees[tabId]?.leaves().first?.bridge.state.pwd
    guard let path = (focusedPWD ?? fallbackPWD)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !path.isEmpty
    else {
      return nil
    }
    return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
  }

  /// Appends a notification from an agent hook on a specific surface.
  func appendHookNotification(title: String, body: String, surfaceID: UUID) {
    guard hasSurfaceForNotification(surfaceID) else {
      terminalStateLogger.debug("Dropped hook notification for unknown surface \(surfaceID) in worktree \(worktree.id)")
      return
    }
    // Record for deduplication against later OSC 9 notifications.
    if let normalized = Self.normalizedText("\(title) \(body)") {
      recentHookBySurfaceID[surfaceID] = (text: normalized, recordedAt: now)
    }
    appendNotification(title: title, body: body, surfaceId: surfaceID, fromHook: true)
  }

  private func hasSurfaceForNotification(_ surfaceID: UUID) -> Bool {
    if surfaces[surfaceID] != nil { return true }
    #if DEBUG
      return testSurfaceIDsByTab.values.contains { $0.contains(surfaceID) }
    #else
      return false
    #endif
  }

  private func appendNotification(
    title: String,
    body: String,
    surfaceId: UUID,
    fromHook: Bool = false
  ) {
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !(trimmedTitle.isEmpty && trimmedBody.isEmpty) else { return }
    if notificationsEnabled {
      let previousHasUnseen = hasUnseenNotification
      let isRead = isSelected() && isFocusedSurface(surfaceId)
      notifications.insert(
        WorktreeTerminalNotification(
          surfaceId: surfaceId,
          title: trimmedTitle,
          body: trimmedBody,
          isRead: isRead
        ),
        at: 0
      )
      emitNotificationIndicatorIfNeeded(previousHasUnseen: previousHasUnseen)
    }
    // Suppress OSC 9 system notifications that duplicate a recent hook notification.
    if !fromHook, shouldSuppressDesktopNotification(title: trimmedTitle, body: trimmedBody, surfaceId: surfaceId) {
      return
    }
    onNotificationReceived?(trimmedTitle, trimmedBody)
  }

  // MARK: - Notification deduplication (matches supaterm's approach).

  private static let notificationCoalescingWindow: TimeInterval = 2

  private static let genericCompletionTexts: Set<String> = [
    "agent turn complete",
    "task complete",
    "turn complete",
  ]

  private func shouldSuppressDesktopNotification(title: String, body: String, surfaceId: UUID) -> Bool {
    guard
      let terminalText = Self.normalizedText("\(title) \(body)"),
      let recent = recentHookBySurfaceID[surfaceId],
      now.timeIntervalSince(recent.recordedAt) <= Self.notificationCoalescingWindow
    else {
      return false
    }
    if terminalText == recent.text { return true }
    if recent.text.hasPrefix(terminalText) { return true }
    if Self.genericCompletionTexts.contains(terminalText) { return true }
    return false
  }

  private static func normalizedText(_ value: String) -> String? {
    let collapsed =
      value
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
      .lowercased()
      .trimmingCharacters(in: .punctuationCharacters)
    return collapsed.isEmpty ? nil : collapsed
  }

  private func cleanupSurfaceState(for surfaceID: UUID) {
    if pendingTerminalClose?.target == .surface(surfaceID) {
      pendingTerminalClose = nil
    }
    preauthorizedCloseSurfaceIDs.remove(surfaceID)
    recentHookBySurfaceID.removeValue(forKey: surfaceID)
    busyPIDsBySurface.removeValue(forKey: surfaceID)
    surfaces.removeValue(forKey: surfaceID)
  }

  private func removeTree(for tabId: TerminalTabID) {
    guard let tree = trees.removeValue(forKey: tabId) else { return }
    for surface in tree.leaves() {
      surface.closeSurface()
      cleanupSurfaceState(for: surface.id)
    }
    focusedSurfaceIdByTab.removeValue(forKey: tabId)
    tabIsRunningById.removeValue(forKey: tabId)
    creationSurfaceIDByTab.removeValue(forKey: tabId)
    #if DEBUG
      testSurfaceIDsByTab.removeValue(forKey: tabId)
      testBusySurfaceIDsByTab.removeValue(forKey: tabId)
    #endif
  }

  func tabId(containing surfaceId: UUID) -> TerminalTabID? {
    for (tabId, tree) in trees where tree.find(id: surfaceId) != nil {
      return tabId
    }
    return nil
  }

  private func isFocusedSurface(_ surfaceId: UUID) -> Bool {
    guard let selectedTabId = tabManager.selectedTabId else {
      return false
    }
    return focusedSurfaceIdByTab[selectedTabId] == surfaceId
  }

  private func updateRunningState(for tabId: TerminalTabID) {
    guard let tree = trees[tabId] else { return }
    let isRunningNow = tree.leaves().contains { surface in
      isRunningProgressState(surface.bridge.state.progressState)
    }
    tabIsRunningById[tabId] = isRunningNow
    tabManager.updateDirty(tabId, isDirty: isTabBusy(tabId))
    emitTaskStatusIfChanged()
  }

  private func emitTaskStatusIfChanged() {
    let newStatus = taskStatus
    if newStatus != lastReportedTaskStatus {
      lastReportedTaskStatus = newStatus
      onTaskStatusChanged?(newStatus)
    }
  }

  private func emitFocusChangedIfNeeded(_ surfaceId: UUID) {
    guard surfaceId != lastEmittedFocusSurfaceId else { return }
    lastEmittedFocusSurfaceId = surfaceId
    onFocusChanged?(surfaceId)
  }

  private func emitNotificationIndicatorIfNeeded(previousHasUnseen: Bool) {
    if previousHasUnseen != hasUnseenNotification {
      onNotificationIndicatorChanged?()
    }
  }

  private func syncFocusIfNeeded() {
    guard lastWindowIsKey != nil, lastWindowIsVisible != nil else { return }
    applySurfaceActivity()
  }

  private func updateTree(_ tree: SplitTree<GhosttySurfaceView>, for tabId: TerminalTabID) {
    trees[tabId] = tree
    syncFocusIfNeeded()
  }

  private func isRunningProgressState(_ state: ghostty_action_progress_report_state_e?) -> Bool {
    switch state {
    case .some(GHOSTTY_PROGRESS_STATE_SET),
      .some(GHOSTTY_PROGRESS_STATE_INDETERMINATE),
      .some(GHOSTTY_PROGRESS_STATE_PAUSE),
      .some(GHOSTTY_PROGRESS_STATE_ERROR):
      return true
    default:
      return false
    }
  }

  private func mapSplitDirection(_ direction: GhosttySplitAction.NewDirection)
    -> SplitTree<GhosttySurfaceView>.NewDirection
  {
    switch direction {
    case .left:
      return .left
    case .right:
      return .right
    case .top:
      return .top
    case .down:
      return .down
    }
  }

  private func mapFocusDirection(_ direction: GhosttySplitAction.FocusDirection)
    -> SplitTree<GhosttySurfaceView>.FocusDirection
  {
    switch direction {
    case .previous:
      return .previous
    case .next:
      return .next
    case .left:
      return .spatial(.left)
    case .right:
      return .spatial(.right)
    case .top:
      return .spatial(.top)
    case .down:
      return .spatial(.down)
    }
  }

  private func mapResizeDirection(_ direction: GhosttySplitAction.ResizeDirection)
    -> SplitTree<GhosttySurfaceView>.SpatialDirection
  {
    switch direction {
    case .left:
      return .left
    case .right:
      return .right
    case .top:
      return .top
    case .down:
      return .down
    }
  }

  private func handleCloseRequest(for view: GhosttySurfaceView, processAlive: Bool) {
    guard surfaces[view.id] != nil else { return }
    // Ghostty raises `processAlive` only when there is real work to lose: it
    // is false once the child has exited, it honors the user's
    // `confirm-close-surface` config, and on that setting's default it is
    // false while the shell just sits at a prompt. This flag used to be
    // discarded, so a close request killed a running agent on the spot.
    if preauthorizedCloseSurfaceIDs.remove(view.id) == nil,
      processAlive,
      let tabId = tabId(containing: view.id)
    {
      pendingTerminalClose = PendingTerminalClose(
        tabID: tabId,
        target: .surface(view.id),
        closesTab: (trees[tabId]?.leaves().count ?? 0) <= 1
      )
      return
    }
    performCloseRequest(for: view, processAlive: processAlive)
  }

  private func performCloseRequest(for view: GhosttySurfaceView, processAlive: Bool) {
    guard surfaces[view.id] != nil else { return }
    guard let tabId = tabId(containing: view.id), let tree = trees[tabId] else {
      view.closeSurface()
      cleanupSurfaceState(for: view.id)
      return
    }
    guard let node = tree.find(id: view.id) else {
      view.closeSurface()
      cleanupSurfaceState(for: view.id)
      return
    }
    let nextSurface =
      focusedSurfaceIdByTab[tabId] == view.id
      ? tree.focusTargetAfterClosing(node)
      : nil
    let newTree = tree.removing(node)
    view.closeSurface()
    cleanupSurfaceState(for: view.id)
    if !newTree.isEmpty, processAlive {
      onSurfaceClosed?(tabId, view.id)
    }
    if newTree.isEmpty {
      // Closing the tab's last surface *is* closing the tab, so hand off to
      // `closeTab` rather than re-implementing it. The hand-rolled teardown
      // that used to live here skipped `onTabClosed` and never re-focused a
      // sibling tab, which left observers believing a torn-down session was
      // still alive. Dropping the (now empty) tree first makes the
      // `removeTree` inside `closeTab` a no-op — this surface is already gone.
      trees.removeValue(forKey: tabId)
      focusedSurfaceIdByTab.removeValue(forKey: tabId)
      tabIsRunningById.removeValue(forKey: tabId)
      closeTab(tabId)
      return
    }
    updateTree(newTree, for: tabId)
    updateRunningState(for: tabId)
    if focusedSurfaceIdByTab[tabId] == view.id {
      if let nextSurface {
        focusSurface(nextSurface, in: tabId)
      } else {
        focusedSurfaceIdByTab.removeValue(forKey: tabId)
      }
    }
  }

  private func handleGotoTabRequest(_ target: ghostty_action_goto_tab_e) -> Bool {
    let tabs = tabManager.tabs
    guard !tabs.isEmpty else { return false }
    let raw = Int(target.rawValue)
    let selectedIndex = tabManager.selectedTabId.flatMap { selected in
      tabs.firstIndex { $0.id == selected }
    }
    let targetIndex: Int
    if raw <= 0 {
      switch raw {
      case Int(GHOSTTY_GOTO_TAB_PREVIOUS.rawValue):
        let current = selectedIndex ?? 0
        targetIndex = (current - 1 + tabs.count) % tabs.count
      case Int(GHOSTTY_GOTO_TAB_NEXT.rawValue):
        let current = selectedIndex ?? 0
        targetIndex = (current + 1) % tabs.count
      case Int(GHOSTTY_GOTO_TAB_LAST.rawValue):
        targetIndex = tabs.count - 1
      default:
        return false
      }
    } else {
      targetIndex = min(raw - 1, tabs.count - 1)
    }
    selectTab(tabs[targetIndex].id)
    return true
  }

  private func mapDropZone(_ zone: TerminalSplitTreeView.DropZone)
    -> SplitTree<GhosttySurfaceView>.NewDirection
  {
    switch zone {
    case .top:
      return .top
    case .bottom:
      return .down
    case .left:
      return .left
    case .right:
      return .right
    }
  }

  private func nextTabIndex() -> Int {
    let prefix = "\(worktree.name) "
    var maxIndex = 0
    for tab in tabManager.tabs {
      guard tab.title.hasPrefix(prefix) else { continue }
      let suffix = tab.title.dropFirst(prefix.count)
      guard let value = Int(suffix) else { continue }
      maxIndex = max(maxIndex, value)
    }
    return maxIndex + 1
  }
}

nonisolated func makeCommandInput(
  script: String
) -> String? {
  let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return nil }
  return trimmed + "\n"
}

/// Produce a single pty-input line that runs the repo's setup script and
/// the caller's command atomically. Returns `nil` when both are empty.
///
/// Shape: `bash -c '<escaped setup>' && <command>\n`. The setup script
/// runs in a subshell (bash); on success the outer shell continues with
/// the command. See the call site in `WorktreeTerminalState.createTab`
/// for the race-condition this avoids.
nonisolated func composeSetupAndCommand(
  setupScript: String,
  command: String
) -> String? {
  let trimmedSetup = setupScript.trimmingCharacters(in: .whitespacesAndNewlines)
  let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
  switch (trimmedSetup.isEmpty, trimmedCommand.isEmpty) {
  case (true, true): return nil
  case (true, false): return trimmedCommand + "\n"
  case (false, true): return "bash -c \(singleQuoteShell(trimmedSetup))\n"
  case (false, false):
    // `;` (not `&&`) so a failing setup script — submodule init that
    // can't reach a ref, a flaky bootstrap, etc. — doesn't swallow the
    // agent launch. Setup failures are loud in the tab; the agent
    // still gets to run so the user can investigate from inside it.
    // Single-line dispatch is preserved (the original reason `&&` was
    // chosen over a literal newline), so the stdin-race fix still holds.
    return "bash -c \(singleQuoteShell(trimmedSetup)); \(trimmedCommand)\n"
  }
}

/// POSIX single-quote escape: wrap in `'...'`, replace any embedded
/// `'` with the `'\''` escape. Safe for any UTF-8 content, including
/// newlines (preserved inside single quotes).
private nonisolated func singleQuoteShell(_ value: String) -> String {
  "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Longest launch line we'll type into a fresh pty directly. macOS caps a
/// canonical-mode tty line at 1024 bytes (`MAX_CANON` in sys/syslimits.h),
/// and the launch input reaches the pty before the shell has switched the
/// tty to raw mode — anything past the cap is silently dropped by the
/// line discipline, *including* the terminating newline, leaving a
/// truncated command stranded at the prompt. Keep a healthy margin.
nonisolated let maxDirectPtyInputBytes = 900

nonisolated struct WrappedInputLaunch {
  let directoryURL: URL
  let runnerURL: URL
  let commandInput: String
}

/// Wrap an oversized launch command in a self-executing runner file so the
/// line actually typed into the pty stays far below `MAX_CANON`. The
/// runner is invoked *by* the tab's interactive shell, so it inherits the
/// interactive environment (exported PATH and friends); only shell
/// aliases are lost, which generated agent commands don't use.
nonisolated func makeWrappedInputLaunch(
  command: String,
  baseDirectoryURL: URL = FileManager.default.temporaryDirectory
) throws -> WrappedInputLaunch? {
  let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return nil }

  let fileManager = FileManager.default
  let directoryURL = baseDirectoryURL.appending(
    path: "supacool-launch-\(UUID().uuidString.lowercased())",
    directoryHint: .isDirectory
  )
  let runnerURL = directoryURL.appending(path: "run", directoryHint: .notDirectory)
  do {
    try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    try Data(("#!/bin/bash\n" + trimmed + "\n").utf8).write(to: runnerURL, options: [.atomic])
    try fileManager.setAttributes(
      [.posixPermissions: 0o700],
      ofItemAtPath: runnerURL.path(percentEncoded: false)
    )
  } catch {
    try? fileManager.removeItem(at: directoryURL)
    throw error
  }

  return WrappedInputLaunch(
    directoryURL: directoryURL,
    runnerURL: runnerURL,
    commandInput: shellSingleQuoted(runnerURL.path(percentEncoded: false)) + "\n"
  )
}

nonisolated struct BlockingScriptLaunch {
  let directoryURL: URL
  let runnerURL: URL
  let scriptURL: URL
  let shellPathURL: URL
  let commandInput: String
}

nonisolated func makeBlockingScriptLaunch(
  script: String,
  shellPath: String,
  baseDirectoryURL: URL = FileManager.default.temporaryDirectory
) throws -> BlockingScriptLaunch? {
  let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return nil }

  let fileManager = FileManager.default
  let directoryURL = baseDirectoryURL.appending(
    path: "supacool-blocking-script-\(UUID().uuidString.lowercased())",
    directoryHint: .isDirectory
  )
  let runnerURL = directoryURL.appending(path: "run", directoryHint: .notDirectory)
  let scriptURL = directoryURL.appending(path: "script", directoryHint: .notDirectory)
  let shellPathURL = directoryURL.appending(path: "shell-path", directoryHint: .notDirectory)

  do {
    try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    try Data((trimmed + "\n").utf8).write(to: scriptURL, options: [.atomic])
    try Data((shellPath + "\n").utf8).write(to: shellPathURL, options: [.atomic])
    try Data(
      blockingScriptRunnerContents(
        scriptURL: scriptURL,
        shellPathURL: shellPathURL
      ).utf8
    ).write(to: runnerURL, options: [.atomic])
    try fileManager.setAttributes(
      [.posixPermissions: 0o700],
      ofItemAtPath: runnerURL.path(percentEncoded: false)
    )
  } catch {
    try? fileManager.removeItem(at: directoryURL)
    throw error
  }

  return BlockingScriptLaunch(
    directoryURL: directoryURL,
    runnerURL: runnerURL,
    scriptURL: scriptURL,
    shellPathURL: shellPathURL,
    commandInput: shellSingleQuoted(runnerURL.path(percentEncoded: false)) + "\n"
  )
}

nonisolated func blockingScriptRunnerContents(
  scriptURL: URL,
  shellPathURL: URL
) -> String {
  let quotedShellPath = shellSingleQuoted(shellPathURL.path(percentEncoded: false))
  let quotedScriptPath = shellSingleQuoted(scriptURL.path(percentEncoded: false))

  return """
    #!/bin/sh
    set -eu
    IFS= read -r SUPACOOL_SHELL_PATH < \(quotedShellPath)
    "$SUPACOOL_SHELL_PATH" -l \(quotedScriptPath)
    """
}

nonisolated func shellSingleQuoted(_ value: String) -> String {
  "'\(value.replacing("'", with: "'\"'\"'"))'"
}
