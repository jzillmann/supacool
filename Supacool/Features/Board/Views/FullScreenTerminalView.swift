import AppKit
import ComposableArchitecture
import SwiftUI

/// Full-screen terminal view shown when a board card is tapped. Renders
/// the session's single tab via `SingleSessionTerminalView` (which reuses
/// supacode's split-tree machinery), wrapped in a minimal Supacool header
/// with a back button.
///
/// `⌘.`, `⌘B`, or a two-finger swipe left returns to the board. `⌘/`
/// advances to the next terminal in the same board state, and `⌘⇧/`
/// moves to the previous one. Either returns to the board when none remains.
struct FullScreenTerminalView: View {
  let session: AgentSession
  let repositories: IdentifiedArrayOf<Repository>
  let worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry]
  /// Whether the focused-terminal breadcrumb should repeat the repository
  /// name. The window toolbar already names the project when a single repo
  /// is selected, so this can be disabled to avoid duplicate chrome.
  let showsRepositoryNameInHeader: Bool
  let terminalManager: WorktreeTerminalManager
  let onBackToBoard: () -> Void
  let onNewTerminal: () -> Void
  let onRerun: () -> Void
  /// Present for local raw-shell sessions so a detached shell can reopen
  /// the saved split layout and working directories without going through
  /// the new-terminal sheet.
  let onRestoreShellLayout: (() -> Void)?
  /// Present only when the session has a captured agent-native id and an
  /// agent CLI — shell sessions and pre-hook sessions can't be resumed.
  let onResume: (() -> Void)?
  /// Fallback resume path: invokes the agent's own built-in resume picker
  /// (e.g. `claude --resume`). Present for any agent session even if we
  /// never captured a native session id.
  let onResumePicker: (() -> Void)?
  /// Pause/park this session: mark parked and destroy the live PTY tab.
  /// Optional so parked sessions can hide the control.
  let onPark: (() -> Void)?
  /// Move into the parked bucket while keeping the live PTY/tab alive.
  let onParkActive: (() -> Void)?
  /// Clear the parked bit for active parked sessions.
  let onUnpark: (() -> Void)?
  /// Park/Standby with a wake-up time (see `SnoozeOption`). Offered in the
  /// park control's menu, next to Park and Standby.
  let onSnooze: ((SnoozeOption) -> Void)?
  let onRemove: () -> Void
  /// Present only for remote sessions whose ssh link has dropped. Clicked
  /// by the user from the disconnected state to re-spawn ssh and
  /// `tmux attach`.
  let onReconnect: (() -> Void)?
  /// Opens the rename alert owned by `BoardRootView`. Triggered from the
  /// header title (double-click) and its context menu.
  let onRename: () -> Void
  let onTogglePriority: () -> Void
  let serverLifecycle: BoardFeature.ServerLifecycleViewState?
  let onServerLifecycleRefresh: () -> Void
  let onServerLifecycleStart: () -> Void
  let onServerLifecycleStop: () -> Void

  /// Called when the user confirms the "convert to worktree" popover on
  /// the repo-root pill. The board reducer creates the worktree on disk
  /// and types `cd '<path>'` into the focused surface — no surface or
  /// agent churn. Only meaningful while the session is running at the
  /// repo root; on a worktree the pill is not tappable.
  let onConvertToWorktree: (String) -> Void

  /// `⌘←/↑` → `-1`, `⌘→/↓` → `+1`. Signals the parent to open (or
  /// advance) the ⌘-Tab-style session switcher overlay. The overlay
  /// itself handles subsequent arrow keys once presented.
  let onSwitcherMove: (Int) -> Void

  /// Advances to the next terminal in this session's current board state
  /// (Waiting on Me / In Progress / Parked), or back to the board when
  /// this is the last matching session.
  let onNextInCurrentState: () -> Void
  /// Moves to the previous terminal in this session's current board state,
  /// or back to the board when this is the first matching session.
  let onPreviousInCurrentState: () -> Void
  let nextInCurrentStateShortcut: AppShortcut?
  let previousInCurrentStateShortcut: AppShortcut?

  /// Cycle full-screen focus to the next/previous member of this session's
  /// group (⌘⌥. / ⌘⌥⇧.). No-op if the session isn't in a group.
  let onCycleGroup: (GroupCycleDirection) -> Void
  /// Whether this session belongs to a group — gates the header cycle chevron.
  let isInGroup: Bool

  /// Mirrors the board card's auto-observer affordance so the user can
  /// flip the observer on/off without going back to the board.
  let onAutoObserverToggle: () -> Void
  let onAutoObserverPromptChanged: (String) -> Void
  let onAutoObserverRunNow: () -> Void

  /// The reviewer remains a real auxiliary terminal, but its coordination
  /// state is collapsed into this header control until the user opens it.
  var onStartReviewLoop: () -> Void = {}
  var onOpenReviewLoopReviewer: () -> Void = {}
  var onDiagnoseReviewLoop: () -> Void = {}
  var onChooseReviewDecision: (ReviewDecisionChoice) -> Void = { _ in }
  var onStopReviewLoop: () -> Void = {}

  /// Mirrors the board card's right-click "Debug session…" action so the
  /// user can spawn a debug agent without leaving the terminal view.
  let onDebug: () -> Void

  /// Re-fetches worktree info (dirty count, ahead/behind, branch, PR state) for
  /// the session's backing worktree. Useful after on-disk changes made
  /// outside Supacool (e.g. command-line git operations).
  let onRefreshWorktree: () -> Void

  /// Cache-throttled refresh of parsed references/PR states when the PR
  /// reference popover opens.
  let onReferencesPopoverOpened: (() -> Void)?
  var onRefreshPullRequests: (() -> Void)?
  var isRefreshingPullRequests = false

  /// Unlink a wrongly-associated Linear ticket / GitHub PR reference.
  var onRemoveReference: ((SessionReference) -> Void)?

  /// Owner/watcher role per PR plus the ownership verbs. The header is where
  /// the user types into a session, so a PR another session owns warns here.
  var pullRequestOwnership = PullRequestOwnershipChipContext()

  /// Delete a pinned note. Nil hides the notes chip.
  var onRemoveNote: ((SessionNote.ID) -> Void)?

  /// Latest checks/Greptile snapshot per PR reference of this session.
  var prReferenceSnapshots: [String: PullRequestSnapshot] = [:]

  /// Which terminal in `session.terminals` is currently rendered. Pass
  /// `session.primaryTerminalID` for single-terminal sessions.
  let activeTerminalID: UUID
  /// Switch the rendered terminal to the given id (from the session tab
  /// strip). Only meaningful when `session.terminals.count > 1`.
  let onSelectTerminal: (UUID) -> Void
  /// ⌘1–⌘9: pick that tab in the focused session's strip. The reducer
  /// resolves session and tab from live state — see `tabSelectionShortcuts`.
  let onSelectTabDigit: (Int) -> Void
  /// ⌘⇧[ (-1) / ⌘⇧] (+1): step through the focused session's strip with
  /// wrap-around, resolved in the reducer like `onSelectTabDigit`.
  let onCycleTerminal: (Int) -> Void
  /// `+` button in the session tab strip — append a new shell terminal.
  let onAddShellTerminal: () -> Void
  /// Close button on an auxiliary tab in the session tab strip. Refuses
  /// to remove the primary terminal — the session owns that one.
  let onCloseTerminal: (UUID) -> Void
  /// Right-click on a strip tab: move its terminal into the primary tab
  /// as a split pane.
  let onConvertTerminalToSplit: (UUID) -> Void
  /// Right-click on a pane's chip: move the pane out into its own tab.
  let onConvertPaneToTab: (UUID) -> Void

  /// The macOS app opened when the user clicks the diff button. Swap via
  /// `defaults write io.morethan.supacool supacool.gitGuiApp Tower`
  /// (or Fork, GitUp, SourceTree, etc.) until we surface a proper setting.
  @AppStorage("supacool.gitGuiApp") private var gitGuiApp: String = "Fork"

  /// Toggles the "Set Custom…" alert for overriding `gitGuiApp`.
  @State private var isEditingGitGuiApp: Bool = false
  @State private var gitGuiAppDraft: String = ""
  @State private var isInfoPopoverShown: Bool = false
  /// Debounce token for the hover-to-open-title-panel affordance. Cancelled
  /// on hover-out (or when the ⓘ button toggles the panel directly) so a
  /// quick cursor pass over the title doesn't pop the panel open.
  @State private var titleHoverTask: Task<Void, Never>?
  /// Which terminal chip's popover (recent prompts / auto-responder) is
  /// open, keyed by the chip's surface id. Per-terminal controls live on
  /// the chips, not in the session header — a session can run several
  /// agents, and "jump to a recent prompt" must target ONE of them.
  @State private var terminalMenuSurfaceID: UUID?
  @State private var isQuickDiffPresented: Bool = false
  @State private var isConfirmingRemove: Bool = false
  @State private var isConvertPopoverShown: Bool = false
  /// Draft branch name shown in the convert-to-worktree popover.
  /// Initialized from the session display name when the popover opens.
  @State private var convertBranchDraft: String = ""

  /// First leaf we ever observed in this session's tab — the agent's
  /// own surface. Captured the first time the tab has exactly one leaf
  /// so the split toggle can identify it for the lifetime of the
  /// session and never close it by mistake.
  @State private var agentSurfaceID: UUID?

  /// Last `.outputTurn` delta loaded from the persisted transcript when
  /// the session is detached — gives the user a "where was I?" preview
  /// without reattaching. Nil while loading or when no agent turns were
  /// recorded (e.g. session never produced output before dying).
  @State private var lastAgentMessage: String?

  var body: some View {
    VStack(spacing: 0) {
      header
      headerDivider
      terminalBody
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(
      // ⌘/ is the "in/out" toggle — press it here to return to the board
      // (the board binds the same ⌘/ to enter a card). ⌘. now steps to the
      // next session and, at the end of a bucket, also drops back to the
      // board — so spamming ⌘. remains a vim-safe way out. ⌘B / ⌘W below
      // are additional escape hatches.
      Button("Back to Board") { onBackToBoard() }
        .keyboardShortcut("/", modifiers: .command)
        .hidden()
    )
    .background(
      Button("Board") { onBackToBoard() }
        .keyboardShortcut("b", modifiers: .command)
        .hidden()
    )
    .background(
      // ⌘W always goes back to the board — never destructive. It used to
      // close the focused split when the tab had several, which made the
      // key mean two different things depending on invisible state (and
      // raced Ghostty's own ⌘W = close_surface). Splits are closed with
      // ⌘E or the header's split toggle instead.
      Button("Back to Board") { onBackToBoard() }
        .keyboardShortcut("w", modifiers: .command)
        .hidden()
    )
    .background(
      // ⌘⇧D opens the in-house quick-diff sheet.
      Button("Quick Diff") { isQuickDiffPresented = true }
        .keyboardShortcut("d", modifiers: [.command, .shift])
        .hidden()
    )
    .background(
      // ⌘E toggles the shell split beside the agent surface (mirrors
      // the header's split button).
      Button("Toggle Shell Split") { toggleShellSplit() }
        .keyboardShortcut("e", modifiers: .command)
        .hidden()
        // Captures `session`: see `tabSelectionShortcuts` for why that goes stale.
        .id(shellSplitShortcutIdentity)
    )
    .background(
      Button("Next Terminal in State") { onNextInCurrentState() }
        .appKeyboardShortcut(nextInCurrentStateShortcut)
        .hidden()
    )
    .background(
      Button("Previous Terminal in State") { onPreviousInCurrentState() }
        .appKeyboardShortcut(previousInCurrentStateShortcut)
        .hidden()
    )
    // ⌘-Tab-style session switcher. ⌘⌥← / ⌘⌥↑ cycle backward, ⌘⌥→ /
    // ⌘⌥↓ forward — picking ⌘⌥+arrow over plain ⌘+arrow keeps the
    // native "jump to start/end of line" shortcuts inside the terminal
    // surface usable. The overlay (owned by BoardRootView) takes focus
    // once open, so repeated arrow presses while the modifier combo
    // stays held go to the overlay — these bindings only need to fire
    // for the first press.
    .background(switcherShortcuts)
    // ⌘⌥. / ⌘⌥⇧. cycle within this session's group — the board-wide ⌘. /
    // ⌘⇧. nav scoped to "the terminals I pinned together". Fire unconditionally;
    // the reducer no-ops when the session isn't in a group.
    .background(groupCycleShortcuts)
    // ⌘1–⌘8 pick that tab in the strip, ⌘9 the last one. Ghostty's own
    // super+digit `goto_tab` defaults are unbound at launch
    // (`AppShortcuts.reservedGhosttyUnbindArguments`), so these fire
    // whatever holds focus.
    .background(tabSelectionShortcuts)
  }

  /// ⌘1–⌘9 pick a tab, ⌘⇧[ / ⌘⇧] step through them with wrap-around.
  /// Panes inside a tab are Ghostty's business: ⌘[ / ⌘] (goto_split).
  ///
  /// Shifted punctuation is spelled as the character the keystroke produces
  /// (`{`, `}`, `>`) with shift left out of the modifiers — AppKit's key
  /// equivalent convention. SwiftUI matches `"["` + ⌘⇧ against the event's
  /// `{` and never fires, so the key fell through to the terminal instead.
  ///
  /// These buttons must not capture session state, nor be disabled from
  /// it: SwiftUI kept their first action closures (and enabled state) while
  /// the active tab — and even the focused session — changed. A captured
  /// target went stale, so ⌘⇧[ / ⌘⇧] moved once and then never again, and
  /// ⌘1–⌘9 worked only sometimes. The closures send bare intents; the reducer
  /// reads the focused session and its active tab when the key lands.
  private var tabSelectionShortcuts: some View {
    Group {
      ForEach(Array(SessionTabShortcut.digits), id: \.self) { digit in
        Button("Select Tab \(digit)") { onSelectTabDigit(digit) }
          .keyboardShortcut(KeyEquivalent(Character(String(digit))), modifiers: .command)
      }
      Button("Previous Tab") { onCycleTerminal(-1) }
        .keyboardShortcut("{", modifiers: .command)
      Button("Next Tab") { onCycleTerminal(1) }
        .keyboardShortcut("}", modifiers: .command)
    }
    .hidden()
  }

  private var groupCycleShortcuts: some View {
    Group {
      Button("Next in Group") { onCycleGroup(.forward) }
        .keyboardShortcut(".", modifiers: [.command, .option])
      Button("Previous in Group") { onCycleGroup(.backward) }
        // ⌘⌥⇧. — spelled `>` for the same reason as ⌘⇧[ / ⌘⇧] above.
        .keyboardShortcut(">", modifiers: [.command, .option])
    }
    .hidden()
    // The closures cycle from a captured session: see `tabSelectionShortcuts`.
    .id(session.id)
  }

  private var switcherShortcuts: some View {
    Group {
      Button("Prev Session") { onSwitcherMove(-1) }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
      Button("Prev Session (up)") { onSwitcherMove(-1) }
        .keyboardShortcut(.upArrow, modifiers: [.command, .option])
      Button("Next Session") { onSwitcherMove(+1) }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
      Button("Next Session (down)") { onSwitcherMove(+1) }
        .keyboardShortcut(.downArrow, modifiers: [.command, .option])
    }
    .hidden()
  }

  private var header: some View {
    HStack(spacing: 10) {
      Button(action: onBackToBoard) {
        HStack(spacing: 4) {
          Image(systemName: "chevron.left")
            .accessibilityHidden(true)
          Text("Board")
        }
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .help("Return to board (⌘B, ⌘W, ⌘., or two-finger swipe left)")

      Divider().frame(height: 18)

      repoChip
      pullRequestStatus
      // Ticket and title sit side by side (title stripped of the ticket id),
      // PRs follow. No PR reason pill here: the PR stack chip's health marks
      // and the review control already say the same thing.
      referenceChips(.tickets)
      titleText
      if session.isPriority {
        priorityFlag
      }
      referenceChips(.pullRequests)
      if reviewLoopShown != nil || canStartReviewLoop {
        ReviewLoopControl(
          state: reviewLoopShown,
          isPartial: session.isReviewLoopPartial(excluding: pullRequestOwnership.watchedKeys),
          canStart: canStartReviewLoop,
          showsQuickAskReviewer: true,
          startSubject: session.reviewablePullRequestsLabel(excluding: pullRequestOwnership.watchedKeys),
          onStart: onStartReviewLoop,
          onOpenReviewer: onOpenReviewLoopReviewer,
          onDiagnose: onDiagnoseReviewLoop,
          onChoose: onChooseReviewDecision,
          onStop: onStopReviewLoop
        )
      }
      if !session.notes.isEmpty, let onRemoveNote {
        SessionNotesButton(
          notes: session.notes,
          canJump: canJumpToNote,
          onJump: jumpToNote,
          onInsert: insertNote,
          onRemove: { onRemoveNote($0.id) }
        )
      }
      infoButton
      openDiffButton
      splitButton
      groupCycleButton
      Spacer()
      if let serverLifecycle {
        serverLifecycleControl(serverLifecycle)
      }
      overflowMenu
      parkControl
      removeButton
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    // Priority sessions carry the card's pink accent into the terminal
    // view: a tinted header plus the accent rule below. The flag beside the
    // title is the explicit marker; the tint is what you notice from across
    // the room.
    .background(session.isPriority ? priorityColor.opacity(0.10) : .clear)
    // This view stays mounted while focus moves between cards, and a `Menu` can
    // keep the closures of the earlier card. New identity, new closures. The path
    // is part of it because Reveal in Finder captures it, and it can change.
    .id("\(session.id)#\(session.currentWorkspacePath)")
  }

  /// Hairline under the header — a 2 pt pink rule for priority sessions,
  /// mirroring the card's thicker pink border.
  @ViewBuilder
  private var headerDivider: some View {
    if session.isPriority {
      priorityColor.opacity(0.85).frame(height: 2)
    } else {
      Divider()
    }
  }

  /// Same color the board card uses for its priority border and flag.
  private var priorityColor: Color { .orange }

  /// Filled pink flag beside the title, shown only while the session is
  /// marked priority. Clicking it clears the flag (the overflow menu is
  /// the way to set it), so the badge doubles as the undo.
  private var priorityFlag: some View {
    Button(action: onTogglePriority) {
      Image(systemName: "flag.fill")
        .font(.callout.weight(.semibold))
        .foregroundStyle(priorityColor)
        .accessibilityLabel("Priority session")
    }
    .buttonStyle(.plain)
    .help("Priority session — click to remove priority")
  }

  private var titleText: some View {
    Text(session.titleBesideTicketChip)
      .font(.headline)
      .lineLimit(1)
      .contentShape(Rectangle())
      .onTapGesture(count: 2, perform: onRename)
      .onHover(perform: handleTitleHover)
      .contextMenu {
        Button("Rename…", systemImage: "pencil", action: onRename)
      }
      .help("Hover for full title + description · double-click to rename")
      .popover(isPresented: $isInfoPopoverShown, arrowEdge: .bottom) {
        SessionInfoPopover(
          session: session,
          repositoryName: repositories[id: session.repositoryID]?.name,
          worktreeLabel: worktreeLabel,
          onRerun: resolveWorktree() == nil ? onRerun : nil
        )
      }
  }

  private var canStartReviewLoop: Bool {
    session.canStartReviewLoop(excluding: pullRequestOwnership.watchedKeys)
  }

  /// The loop the review control shows; nil when a passed loop is spent,
  /// so the start control offers a fresh review of the new PRs instead.
  private var reviewLoopShown: ReviewLoopState? {
    session.isReviewLoopSpent(excluding: pullRequestOwnership.watchedKeys) ? nil : session.reviewLoop
  }

  /// Catch-all "⋮" menu for less-frequent session actions (priority, rename,
  /// Finder, debug, refresh). It sits beside the park control and trash so
  /// every action on the session lives at the trailing edge; the leading
  /// icons only change what you see. Keep entries here that don't warrant
  /// dedicated toolbar real estate.
  private var overflowMenu: some View {
    Menu {
      Button(action: onTogglePriority) {
        Label(
          session.isPriority ? "Remove priority" : "Mark as priority",
          systemImage: session.isPriority ? "flag.fill" : "flag"
        )
      }
      Button("Rename…", systemImage: "pencil", action: onRename)
      Divider()
      if let url = Self.finderRevealURL(session: session) {
        Button {
          NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
          Label("Reveal in Finder", systemImage: "folder")
        }
      }
      Button {
        onRefreshWorktree()
      } label: {
        Label("Refresh worktree", systemImage: "arrow.clockwise")
      }
      Divider()
      Button(action: onDebug) {
        Label("Debug session…", systemImage: "ladybug")
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 13, weight: .medium))
        .rotationEffect(.degrees(90))
        .modifier(HeaderIconTintStyle(tint: .secondary))
        .accessibilityLabel("More session actions")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More session actions")
  }

  private func serverLifecycleControl(_ lifecycle: BoardFeature.ServerLifecycleViewState) -> some View {
    HStack(spacing: 4) {
      serverLifecycleStatusControl(lifecycle)
      ServerEndpointLinkChip(endpoints: lifecycle.linkableEndpoints)
    }
  }

  private func serverLifecycleStatusControl(_ lifecycle: BoardFeature.ServerLifecycleViewState) -> some View {
    Button {
      switch lifecycle.status {
      case .running:
        onServerLifecycleStop()
      case .stopped:
        onServerLifecycleStart()
      case .unknown, .failed:
        onServerLifecycleRefresh()
      case .checking, .starting, .stopping:
        break
      }
    } label: {
      HStack(spacing: 4) {
        Image(systemName: lifecycle.status.systemImage)
          .font(.caption)
          .accessibilityHidden(true)
        Text(lifecycle.name)
          .font(.caption.weight(.medium))
          .lineLimit(1)
        Text(lifecycle.status.label)
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .foregroundStyle(serverLifecycleColor(lifecycle.status))
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(serverLifecycleColor(lifecycle.status).opacity(0.12))
      .clipShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(lifecycle.status.isBusy)
    .help(lifecycle.tooltip)
    .fixedSize()
  }

  private func serverLifecycleColor(_ status: BoardFeature.ServerLifecycleStatus) -> Color {
    switch status {
    case .running: .green
    case .stopped: .secondary
    case .unknown, .checking: .yellow
    case .starting: .blue
    case .stopping: .orange
    case .failed: .red
    }
  }

  // The agent chip moved from the session header to each terminal: see
  // `paneBadgeView(for:)` (per-pane chip) and the tab-strip labels — a
  // session can run several agents, so a single header chip would lie.

  @ViewBuilder
  private var repoChip: some View {
    if let repo = repositories[id: session.repositoryID] {
      HStack(spacing: 6) {
        if showsRepositoryNameInHeader {
          HStack(spacing: 4) {
            Image(systemName: "folder.fill")
              .font(.caption2)
              .foregroundStyle(.yellow)
              .accessibilityHidden(true)
            Text(repo.name)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        workspaceBadge
      }
    }
  }

  @ViewBuilder
  private var pullRequestStatus: some View {
    if let model = PullRequestStatusModel(
      pullRequest: Self.matchedPullRequest(
        session: session,
        repositories: repositories,
        worktreeInfoByID: worktreeInfoByID
      )
    ) {
      PullRequestStatusButton(model: model)
        .font(.caption)
        .padding(.leading, 2)
    }
  }

  /// `dedupeKey` of the PR whose ball is in the user's court — the reference
  /// stack chip features it, so its glyphs describe the PR that needs you.
  private var actionablePullRequestKey: String? {
    prReferenceSnapshots.actionableReference(for: session, excluding: pullRequestOwnership.watchedKeys)?.dedupeKey
  }

  @ViewBuilder
  private func referenceChips(_ parts: SessionReferenceSummaryChips.Parts) -> some View {
    if !session.references.isEmpty {
      FullScreenReferenceChipsHost(
        repositoryID: session.repositoryID,
        references: session.references,
        onPullRequestsPopoverOpened: onReferencesPopoverOpened,
        onRefreshPullRequests: onRefreshPullRequests,
        isRefreshingPullRequests: isRefreshingPullRequests,
        onRemoveReference: onRemoveReference,
        prReferenceSnapshots: prReferenceSnapshots,
        actionablePullRequestKey: actionablePullRequestKey,
        pullRequestOwnership: pullRequestOwnership,
        parts: parts
      )
    }
  }

  /// Always-on workspace badge beside the repo name. On a worktree it
  /// shows the branch in accent color; at repo root it shows a compact
  /// home icon so the user can tell they are in the tracked working copy.
  @ViewBuilder
  private var workspaceBadge: some View {
    if let worktreeLabel {
      HStack(spacing: 3) {
        Image(systemName: "arrow.triangle.branch")
          .font(.caption2)
          .accessibilityHidden(true)
        Text(worktreeLabel)
          .font(.caption.weight(.medium))
          .lineLimit(1)
      }
      .foregroundStyle(Color.accentColor)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color.accentColor.opacity(0.12))
      .clipShape(Capsule())
      .help("Running in worktree \(worktreeLabel)")
    } else {
      Button {
        convertBranchDraft = suggestedBranchName(from: session.displayName)
        isConvertPopoverShown = true
      } label: {
        Image(systemName: "house")
          .font(.caption.weight(.medium))
          .accessibilityLabel("Repo root")
          .foregroundStyle(.orange)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.orange.opacity(0.12))
          .clipShape(Capsule())
      }
      .buttonStyle(.plain)
      .help("Running at repo root — click to create a worktree and cd into it.")
      .popover(isPresented: $isConvertPopoverShown, arrowEdge: .bottom) {
        convertToWorktreePopover
      }
    }
  }

  /// Popover content for the repo-root pill. Collects a branch name and
  /// commits the "create worktree + type `cd`" flow — see
  /// `BoardFeature.convertSessionToWorktree`.
  private var convertToWorktreePopover: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Create worktree")
        .font(.subheadline.weight(.semibold))
      Text("Creates a new branch + worktree, then types `cd '<path>'` into this terminal for you to run.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      TextField("branch-name", text: $convertBranchDraft)
        .textFieldStyle(.roundedBorder)
        .onSubmit { submitConvertToWorktree() }
      HStack {
        Spacer()
        Button("Cancel") { isConvertPopoverShown = false }
          .keyboardShortcut(.cancelAction)
        Button("Create") { submitConvertToWorktree() }
          .keyboardShortcut(.defaultAction)
          .disabled(trimmedConvertBranch.isEmpty)
      }
    }
    .padding(14)
    .frame(width: 320)
  }

  private var trimmedConvertBranch: String {
    convertBranchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func submitConvertToWorktree() {
    let name = trimmedConvertBranch
    guard !name.isEmpty else { return }
    onConvertToWorktree(name)
    isConvertPopoverShown = false
  }

  /// Best-effort slugifier: lowercases, keeps [a-z0-9], collapses any
  /// run of other characters into a single `-`, trims leading/trailing
  /// dashes, and caps at 40 chars so git-wt directory paths don't blow
  /// up. Returns an empty string for pathological input — the popover
  /// keeps the Create button disabled until the user types something.
  private func suggestedBranchName(from source: String) -> String {
    var result = ""
    var previousWasDash = false
    for scalar in source.lowercased().unicodeScalars {
      let char = Character(scalar)
      if char.isLetter || char.isNumber {
        result.append(char)
        previousWasDash = false
      } else if !previousWasDash {
        result.append("-")
        previousWasDash = true
      }
    }
    let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return String(trimmed.prefix(40))
  }

  /// Combined diff button: left-click opens the in-house QuickDiffSheet;
  /// right-click lets the user pick between the built-in view and any
  /// external git GUI (Fork, Tower, etc.). Isolated into its own child view
  /// so periodic `git status` polling never invalidates `FullScreenTerminalView`
  /// or its live Ghostty terminal container.
  @ViewBuilder
  private var openDiffButton: some View {
    FullScreenDiffButton(
      sessionID: session.id,
      workspacePath: session.currentWorkspacePath,
      gitGuiApp: $gitGuiApp,
      isQuickDiffPresented: $isQuickDiffPresented,
      isEditingGitGuiApp: $isEditingGitGuiApp,
      gitGuiAppDraft: $gitGuiAppDraft,
      gitGuiPresets: Self.gitGuiPresets,
      openInGitGui: openInGitGui
    )
  }

  /// Small ⓘ button in the header that surfaces the session's initial
  /// config (prompt, agent, repo, worktree, captured resume id). Toggles
  /// the same `isInfoPopoverShown` state the hover-on-title affordance
  /// drives; the popover itself is anchored on the title (its conceptual
  /// owner) so the panel always points at the title + description.
  private var infoButton: some View {
    Button {
      titleHoverTask?.cancel()
      isInfoPopoverShown.toggle()
    } label: {
      Image(systemName: "info.circle")
        .font(.system(size: 13, weight: .medium))
        .modifier(HeaderIconStyle())
        .accessibilityLabel("Show session details")
    }
    .buttonStyle(.plain)
    .help("Show session details")
  }

  /// Open the info panel after a short dwell so brushing the cursor across
  /// the title doesn't flicker it open. Cancel the pending open on hover-out;
  /// once shown the popover handles its own (click-outside) dismissal, so we
  /// never force-close it from here — that would yank it away the instant the
  /// user moves toward the panel to copy the prompt.
  private func handleTitleHover(_ hovering: Bool) {
    titleHoverTask?.cancel()
    guard hovering, !isInfoPopoverShown else { return }
    titleHoverTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled else { return }
      isInfoPopoverShown = true
    }
  }

  /// Header button that pops up a list of reconstructed prompts from the
  /// session's transcript file. Selecting one fires Ghostty's search
  /// binding pre-populated with that prompt's first ~40 chars, so the
  /// user lands on the matching spot in the scrollback.
  /// Park control beside delete. A primary-action menu: clicking the label
  /// parks and tears down the tab, while the disclosure chevron reveals
  /// Standby (hide the card without interrupting the running terminal) and
  /// the Snooze presets. Standby only shows when a live terminal backs the
  /// session; with neither Standby nor Snooze it falls back to a plain
  /// one-click Park button. When viewing a standby session, the same slot
  /// becomes Unpark.
  @ViewBuilder
  private var parkControl: some View {
    if let onPark {
      if onParkActive != nil || onSnooze != nil {
        Menu {
          Button("Park", systemImage: "parkingsign", action: onPark)
          if let onParkActive {
            Button("Standby", systemImage: "bolt.circle", action: onParkActive)
          }
          if let onSnooze {
            Divider()
            Section("Snooze Until") {
              ForEach(SnoozeOption.allCases) { option in
                Button(option.label, systemImage: option.systemImage) { onSnooze(option) }
              }
            }
          }
        } label: {
          Image(systemName: "pause.fill")
            .font(.system(size: 13, weight: .medium))
            .modifier(HeaderIconStyle())
            .accessibilityLabel("Park session and stop the terminal")
        } primaryAction: {
          onPark()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Park and stop the terminal. Open the menu for Standby (park but keep the terminal running) or Snooze.")
      } else {
        Button(action: onPark) {
          Image(systemName: "pause.fill")
            .font(.system(size: 13, weight: .medium))
            .modifier(HeaderIconStyle())
            .accessibilityLabel("Park session")
        }
        .buttonStyle(.plain)
        .help("Park session")
      }
    } else if let onUnpark {
      Button(action: onUnpark) {
        Image(systemName: "play.fill")
          .font(.system(size: 13, weight: .medium))
          .modifier(HeaderIconStyle())
          .accessibilityLabel("Unpark session")
      }
      .buttonStyle(.plain)
      .help("Unpark session")
    }
  }

  /// Trash button at the right edge of the header. Trips a
  /// confirmation dialog before invoking `onRemove`, so a stray click
  /// can't nuke an active session in one shot. No keyboard shortcut —
  /// the terminal surface owns all common modifier+key combos.
  private var removeButton: some View {
    Button {
      isConfirmingRemove = true
    } label: {
      Image(systemName: "trash")
        .font(.system(size: 13, weight: .medium))
        .modifier(HeaderIconStyle())
        .accessibilityLabel("Delete this session")
    }
    .buttonStyle(.plain)
    .help("Delete this session")
    .confirmationDialog(
      "Delete \"\(session.displayName)\"?",
      isPresented: $isConfirmingRemove,
      titleVisibility: .visible
    ) {
      Button("Delete", role: .destructive, action: onRemove)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Removes the session card and its terminal. Worktree directories created by Supacool are also deleted.")
    }
  }

  /// Header button that toggles a single shell split beside the agent
  /// surface. Only ever toggles between 1 and 2 leaves: clicking when a
  /// split exists (no matter who created it — us or Ghostty's ⌘D)
  /// closes every non-agent leaf. Mirrored by ⌘E.
  @ViewBuilder
  private var splitButton: some View {
    let worktree = resolveWorktree()
    let isSplit = hasUntrackedLeaf(worktree: worktree)
    Button {
      toggleShellSplit()
    } label: {
      Image(systemName: isSplit ? "rectangle" : "rectangle.split.2x1")
        .font(.system(size: 13, weight: .medium))
        .modifier(HeaderIconStyle())
        .accessibilityLabel(isSplit ? "Close the shell split" : "Open a shell split in this session")
    }
    .buttonStyle(.plain)
    .disabled(worktree == nil)
    .help(isSplit ? "Close the shell split (⌘E)" : "Open a plain shell split in this session (⌘E)")
    .onChange(of: session.id) { _, _ in agentSurfaceID = nil }
    .task(id: session.id) { captureAgentSurfaceIfNeeded() }
  }

  /// "Next in group" chevron — only shown when this session is pinned into a
  /// group. Advances to the next member; ⌘⌥. does the same from the keyboard,
  /// ⌘⌥⇧. steps backward.
  @ViewBuilder private var groupCycleButton: some View {
    if isInGroup {
      Button {
        onCycleGroup(.forward)
      } label: {
        Image(systemName: "pin.circle.fill")
          .font(.system(size: 13, weight: .medium))
          .modifier(HeaderIconStyle())
          .foregroundStyle(.orange)
          .accessibilityLabel("Next terminal in this group")
      }
      .buttonStyle(.plain)
      .help("Next terminal in this group (⌘⌥.) · ⌘⌥⇧. for previous")
    }
  }

  /// Toggle the shell split beside the agent surface. With untracked
  /// (plain shell) leaves present, close them so the toolbar always
  /// returns to the tracked-panes-only state. Otherwise split to the
  /// right. Tracked = the tab's own (creation) surface plus every
  /// hook-adopted agent pane — a second agent's pane is never closed by
  /// ⌘E, only its plain shell siblings are.
  /// Everything `toggleShellSplit` reads from `session`. A pane adopted after
  /// the shortcut was built must count as tracked, or ⌘E would close it.
  private var shellSplitShortcutIdentity: [String] {
    [session.id.uuidString, session.worktreeID, session.repositoryID]
      + session.terminals.map { "\($0.id)>\(String(describing: $0.hostTabID))" }
  }

  private func toggleShellSplit() {
    guard let worktree = resolveWorktree() else { return }
    let state = terminalManager.state(for: worktree) { false }
    let tabID = TerminalTabID(rawValue: session.id)
    guard state.containsTabTree(tabID) else { return }
    let leaves = state.splitTree(for: tabID).leaves()
    captureAgentSurfaceIfNeeded(leaves: leaves)
    let untracked = leaves.filter { !isTrackedSurface($0.id, in: state, tabID: tabID) }
    if !untracked.isEmpty {
      for leaf in untracked {
        _ = state.closeSurface(id: leaf.id)
      }
    } else {
      _ = state.splitFocusedSurface(in: tabID, direction: .right)
    }
  }

  /// Whether a surface backs a tracked terminal: the tab's own creation
  /// surface (falling back to the legacy single-leaf capture) or an
  /// adopted agent pane's persisted terminal.
  private func isTrackedSurface(
    _ surfaceID: UUID,
    in state: WorktreeTerminalState,
    tabID: TerminalTabID
  ) -> Bool {
    if let pane = session.terminal(id: surfaceID), pane.hostTabID != nil { return true }
    if let creationSurfaceID = state.creationSurfaceID(for: tabID) {
      return surfaceID == creationSurfaceID
    }
    return surfaceID == agentSurfaceID
  }

  /// True when the session's primary tab has at least one plain-shell
  /// leaf — i.e. something ⌘E would close. Adopted agent panes don't
  /// count; they belong to the composition, not the toggle.
  private func hasUntrackedLeaf(worktree: Worktree?) -> Bool {
    guard let worktree else { return false }
    let state = terminalManager.state(for: worktree) { false }
    let tabID = TerminalTabID(rawValue: session.id)
    guard state.containsTabTree(tabID) else { return false }
    return state.splitTree(for: tabID).leaves().contains {
      !isTrackedSurface($0.id, in: state, tabID: tabID)
    }
  }

  /// Equatable token capturing every piece of state that affects per-pane
  /// badge rendering so `TerminalSplitAXContainerView` skips replacing
  /// `hostingView.rootView = AnyView(...)` when unrelated header state changes.
  private var paneBadgeVersion: [String] {
    var tokens: [String] = [
      activeTerminalID.uuidString,
      terminalMenuSurfaceID?.uuidString ?? "",
      session.autoObserver ? "1" : "0",
      session.autoObserverPrompt,
    ]
    for terminal in session.terminals where terminal.role == .agent {
      let activity = liveActivity(for: terminal)
      tokens.append(
        "\(terminal.id):\(terminal.hostTabID?.uuidString ?? ""):\(terminal.agent?.id ?? ""):\(activity)"
      )
    }
    return tokens
  }

  /// Resolve the chip shown on a split leaf: an adopted agent pane's own
  /// terminal, or — on the tab's creation surface (single leaf for legacy
  /// tabs) — the active tab terminal when it runs an agent. Plain shell
  /// panes get nothing.
  private func paneBadgeView(for surfaceID: UUID) -> AnyView? {
    guard let terminal = badgeTerminal(for: surfaceID) else { return nil }
    let isPresented = Binding<Bool>(
      get: { terminalMenuSurfaceID == surfaceID },
      set: { terminalMenuSurfaceID = $0 ? surfaceID : nil }
    )
    return AnyView(
      SessionTerminalBadge(
        agent: terminal.agent,
        activity: liveActivity(for: terminal),
        onTap: { terminalMenuSurfaceID = surfaceID }
      )
      .contextMenu {
        if terminal.hostTabID != nil {
          Button {
            onConvertPaneToTab(terminal.id)
          } label: {
            Label("Convert to Tab", systemImage: "rectangle.topthird.inset.filled")
          }
          .help("Move this pane out into its own tab in the session strip")
          // Same rule as the tab strip: everything but the session's
          // primary terminal can be closed from its own right-click menu.
          if terminal.id != session.primaryTerminalID {
            Divider()
            Button(role: .destructive) {
              onCloseTerminal(terminal.id)
            } label: {
              Label("Close Terminal", systemImage: "xmark")
            }
            .help("Close this pane and end its shell")
          }
        }
      }
      .popover(isPresented: isPresented, arrowEdge: .top) {
        terminalChipPopover(for: terminal)
      }
    )
  }

  /// The per-terminal controls behind a chip click: recent prompts scoped
  /// and targeted to THIS terminal, plus the auto-responder on the primary
  /// agent's chip (the observer engine watches the session's primary
  /// conversation — per-agent observation is a future extension).
  @ViewBuilder
  private func terminalChipPopover(for terminal: SessionTerminal) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      RecentPromptsPopover(
        tabID: TerminalTabID(rawValue: terminal.hostTabID ?? terminal.id),
        onJump: { needle in
          terminalMenuSurfaceID = nil
          jumpToPrompt(needle, in: terminal)
        }
      )
      if terminal.id == session.primaryTerminalID {
        Divider()
        AutoObserverPopover(
          session: session,
          onToggle: onAutoObserverToggle,
          onPromptChanged: onAutoObserverPromptChanged,
          onRunNow: onAutoObserverRunNow
        )
      }
    }
  }

  /// Scrollback search for a recent prompt, aimed at the chip's terminal:
  /// pane terminals get their surface focused first so the search binding
  /// runs against the right pane, not whichever split held focus.
  private func jumpToPrompt(_ needle: String, in terminal: SessionTerminal) {
    if terminal.hostTabID != nil, let worktree = resolveWorktree() {
      let state = terminalManager.state(for: worktree) { false }
      _ = state.focusSurface(id: terminal.id)
    }
    terminalManager.performBindingAction(
      worktreeID: session.worktreeID,
      action: "search:\(needle)"
    )
  }

  /// The tab a note's terminal lives in: an adopted pane's host tab, else
  /// the terminal's own tab.
  private func noteTabID(_ note: SessionNote) -> TerminalTabID? {
    guard let terminal = session.terminal(id: note.terminalID) else { return nil }
    return TerminalTabID(rawValue: terminal.hostTabID ?? terminal.id)
  }

  private func canJumpToNote(_ note: SessionNote) -> Bool {
    guard let tabID = noteTabID(note) else { return false }
    return terminalManager.sessionTabExists(worktreeID: session.worktreeID, tabID: tabID)
  }

  /// Bring the note's tab to the front and scroll its surface to the note.
  private func jumpToNote(_ note: SessionNote) {
    guard let tabID = noteTabID(note), let needle = note.searchNeedle,
      let worktree = resolveWorktree()
    else { return }
    onSelectTerminal(tabID.rawValue)
    let state = terminalManager.state(for: worktree) { false }
    state.revealText(needle, surfaceID: note.surfaceID, tabID: tabID)
  }

  /// Type the note into the session's agent prompt, unsent.
  private func insertNote(_ note: SessionNote) {
    terminalManager.handleCommand(
      .sendText(
        worktreeID: session.worktreeID,
        tabID: TerminalTabID(rawValue: session.primaryTerminalID),
        text: note.text
      )
    )
  }

  private func badgeTerminal(for surfaceID: UUID) -> SessionTerminal? {
    if let pane = session.terminal(id: surfaceID), pane.hostTabID != nil, pane.role == .agent {
      return pane
    }
    guard let active = session.terminal(id: activeTerminalID), active.role == .agent,
      let worktree = resolveWorktree()
    else { return nil }
    let state = terminalManager.state(for: worktree) { false }
    let tabID = TerminalTabID(rawValue: activeTerminalID)
    guard state.containsTabTree(tabID) else { return nil }
    if let creationSurfaceID = state.creationSurfaceID(for: tabID) {
      return creationSurfaceID == surfaceID ? active : nil
    }
    // Legacy tab without creation tracking: chip only when unambiguous.
    return state.splitTree(for: tabID).leaves().count == 1 ? active : nil
  }

  /// Live activity for one terminal's chip: pane terminals read their own
  /// surface's busy latch; tab terminals read the tab's fused activity.
  private func liveActivity(for terminal: SessionTerminal) -> AgentActivity {
    if terminal.hostTabID != nil {
      return terminalManager.isAgentSurfaceBusy(
        worktreeID: session.worktreeID,
        surfaceID: terminal.id
      ) ? .working : .idle
    }
    return terminalManager.agentActivity(
      worktreeID: session.worktreeID,
      tabID: TerminalTabID(rawValue: terminal.id)
    )
  }

  private func captureAgentSurfaceIfNeeded(leaves: [GhosttySurfaceView]? = nil) {
    guard agentSurfaceID == nil else { return }
    let resolved: [GhosttySurfaceView]
    if let leaves {
      resolved = leaves
    } else {
      guard let worktree = resolveWorktree() else { return }
      let state = terminalManager.state(for: worktree) { false }
      let tabID = TerminalTabID(rawValue: session.id)
      guard state.containsTabTree(tabID) else { return }
      resolved = state.splitTree(for: tabID).leaves()
    }
    if resolved.count == 1 {
      agentSurfaceID = resolved[0].id
    }
  }

  /// Built-in presets for the right-click menu. Manually curated — these
  /// are the common macOS git GUIs. Custom entries go through the
  /// "Set Custom…" alert.
  private static let gitGuiPresets: [String] = [
    "Fork",
    "Tower",
    "GitUp",
    "SourceTree",
    "GitHub Desktop",
    "Sublime Merge",
    "GitKraken",
  ]

  private func openInGitGui(url: URL) {
    let process = Process()
    process.launchPath = "/usr/bin/open"
    process.arguments = ["-a", gitGuiApp, url.path]
    do {
      try process.run()
    } catch {
      // Fall back to Finder if the configured app isn't installed. Users
      // see Finder instead of silence; they can then set a different app.
      NSWorkspace.shared.open(url)
    }
  }

  /// The worktree's branch (or its directory name as a fallback) — shown
  /// only when the session is running in a dedicated worktree, not at the
  /// repo root. Returns `nil` for directory-mode sessions so we don't
  /// duplicate the repo name. Reads `currentWorkspacePath` so that a
  /// session converted from repo root to a worktree shows the new branch
  /// immediately, even though its underlying terminal state stays keyed
  /// on the original `worktreeID`.
  private var worktreeLabel: String? {
    guard let repo = repositories[id: session.repositoryID] else { return nil }
    let rootPath = repo.rootURL.standardizedFileURL.path(percentEncoded: false)
    let workspacePath = session.currentWorkspacePath
    guard workspacePath != rootPath else { return nil }
    if let worktree = repo.worktrees.first(where: { $0.id == workspacePath }) {
      return worktree.branch ?? worktree.name
    }
    return URL(fileURLWithPath: workspacePath).lastPathComponent
  }

  @MainActor
  static func finderRevealURL(session: AgentSession) -> URL? {
    guard !session.isRemote else { return nil }
    let path = session.currentWorkspacePath
    guard !path.isEmpty else { return nil }
    return URL(fileURLWithPath: path).standardizedFileURL
  }

  @MainActor
  static func matchedPullRequest(
    session: AgentSession,
    repositories: IdentifiedArrayOf<Repository>,
    worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry]
  ) -> GithubPullRequest? {
    guard let repo = repositories[id: session.repositoryID] else { return nil }
    let rootPath = repo.rootURL.standardizedFileURL.path(percentEncoded: false)
    let workspacePath = session.currentWorkspacePath
    guard workspacePath != rootPath else { return nil }
    guard let worktree = repo.worktrees.first(where: { $0.id == workspacePath }) else {
      return nil
    }
    let pullRequest = worktreeInfoByID[workspacePath]?.pullRequest
    guard let pullRequest else { return nil }
    guard pullRequest.headRefName == nil || pullRequest.headRefName == worktree.name else {
      return nil
    }
    return pullRequest
  }

  @ViewBuilder
  private var terminalBody: some View {
    if let worktree = resolveWorktree() {
      // Render only THIS session's tab — not the worktree's whole tab
      // bar + all sibling tabs. The board is the tab-bar-equivalent in
      // Supacool; each card is one session, and clicking one should
      // show only that session's terminal tree.
      VStack(spacing: 0) {
        // Pane terminals render inside their host tab's split tree, so
        // the strip shows tab terminals only.
        if session.tabTerminals.count > 1 {
          SessionTerminalTabStrip(
            terminals: session.tabTerminals,
            primaryTerminalID: session.primaryTerminalID,
            activeTerminalID: activeTerminalID,
            activity: { terminal in
              terminal.role == .agent ? liveActivity(for: terminal) : nil
            },
            onSelect: onSelectTerminal,
            onClose: onCloseTerminal,
            onAdd: onAddShellTerminal,
            onConvertToSplit: onConvertTerminalToSplit
          )
          .id(session.id)
        }
        SingleSessionTerminalView(
          worktree: worktree,
          tabID: TerminalTabID(rawValue: activeTerminalID),
          manager: terminalManager,
          paneBadgeVersion: paneBadgeVersion,
          paneBadge: { surfaceID in paneBadgeView(for: surfaceID) }
        )
        .id(activeTerminalID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .ignoresSafeArea(.container, edges: .bottom)
    } else if session.isRemote {
      // Their buttons own the default-action key, so they must not outlive the card.
      disconnectedRemoteState.id(session.id)
    } else {
      detachedState.id(session.id)
    }
  }

  /// Shown when a remote session's ssh surface has died. Tmux on the far
  /// side almost always survived, so the primary affordance is Reconnect
  /// (re-spawn ssh → `tmux new-session -A`), not Rerun.
  private var disconnectedRemoteState: some View {
    VStack(spacing: 14) {
      Image(systemName: "bolt.slash.fill")
        .font(.system(size: 48))
        .foregroundStyle(.red)
        .accessibilityHidden(true)
      Text("Disconnected from remote")
        .font(.title3.weight(.medium))
      Text("""
        The SSH link dropped. Your tmux session on the remote almost \
        certainly survived — click Reconnect to re-attach.
        """)
      .font(.callout)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .frame(maxWidth: 420)

      HStack(spacing: 10) {
        Button(role: .destructive) {
          onRemove()
        } label: {
          Label("Remove", systemImage: "trash")
        }
        Button("Back to Board", action: onBackToBoard)
        if let onReconnect {
          Button("Reconnect", systemImage: "arrow.clockwise", action: onReconnect)
            .keyboardShortcut(.defaultAction)
            .help("Re-spawn ssh and tmux attach to the existing remote session")
        }
      }
    }
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var detachedDescription: String {
    if session.agent == nil {
      return """
        The underlying shell process is gone — most likely because the app relaunched. \
        Restore the saved layout to reopen panes in their last known folders.
        """
    }
    return """
      The underlying terminal process is gone — most likely because the app \
      relaunched. The original prompt is preserved.
      """
  }

  private var detachedPromptLabel: String {
    session.agent == nil ? "Initial command" : "Original prompt"
  }

  private var shouldShowRerunButton: Bool {
    session.agent != nil || !session.initialPrompt.isEmpty
  }

  private var detachedRerunLabel: String {
    session.agent == nil ? "Rerun Command" : "Rerun"
  }

  private var detachedState: some View {
    VStack(spacing: 14) {
      Image(systemName: "moon.zzz.fill")
        .font(.system(size: 48))
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text("Session detached")
        .font(.title3.weight(.medium))
      Text(detachedDescription)
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)

      if session.agent != nil || !session.initialPrompt.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          Label(detachedPromptLabel, systemImage: "quote.opening")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Text(session.initialPrompt)
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: 460)
        .padding(.top, 6)
      }

      if let lastAgentMessage {
        VStack(alignment: .leading, spacing: 4) {
          Label("Last response", systemImage: "bubble.left")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          ScrollView {
            Text(lastAgentMessage)
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 180)
          .padding(10)
          .background(Color.secondary.opacity(0.08))
          .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: 460)
      }

      HStack(spacing: 10) {
        Button(role: .destructive) {
          onRemove()
        } label: {
          Label("Remove", systemImage: "trash")
        }
        if let onRestoreShellLayout {
          Button("Restore Layout", systemImage: "rectangle.split.3x1", action: onRestoreShellLayout)
            .keyboardShortcut(.defaultAction)
            .help("Reopen shell panes using the last saved layout and working directories")
        }
        if shouldShowRerunButton {
          let rerunIsDefault = onRestoreShellLayout == nil && onResume == nil && onResumePicker == nil
          Button(detachedRerunLabel, systemImage: "arrow.clockwise", action: onRerun)
            .keyboardShortcut(rerunIsDefault ? KeyboardShortcut.defaultAction : nil)
        }
        if let onResume {
          Button("Resume", systemImage: "play.circle", action: onResume)
            .keyboardShortcut(.defaultAction)
            .help("Resume the captured \(AgentType.displayName(for: session.agent)) session")
        } else if let onResumePicker {
          Button("Resume…", systemImage: "play.circle", action: onResumePicker)
            .help(
              """
              No session id was captured. Launches \
              \(AgentType.displayName(for: session.agent))'s built-in session picker for this directory.
              """
            )
        }
        Button("Back to Board", action: onBackToBoard)
      }
    }
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task(id: session.id) {
      await loadLastAgentMessage()
    }
  }

  /// Read the persisted transcript for this session and surface the most
  /// recent `.outputTurn` delta (what the agent said last) as a preview.
  /// Runs off-main since the file can be large; on Swift 6 the static
  /// `loadEntries` is `nonisolated` so a detached Task is the cleanest hop.
  private func loadLastAgentMessage() async {
    // TerminalTabID's initializer is main-actor-isolated under Swift 6's
    // global @MainActor — construct it here, then capture the value into
    // the detached Task so the disk read happens off-main.
    let tabID = TerminalTabID(rawValue: session.id)
    let preview = await Task.detached(priority: .userInitiated) { [tabID] () -> String? in
      let entries = TranscriptReader.loadEntries(tabID: tabID)
      for entry in entries.reversed() {
        guard case .outputTurn(_, let delta, _) = entry else { continue }
        let trimmed = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        // Cap the preview so a multi-thousand-line dump doesn't blow up the
        // detached card. The ScrollView still lets the user scroll within.
        let maxChars = 4_000
        if trimmed.count > maxChars {
          return String(trimmed.suffix(maxChars))
        }
        return trimmed
      }
      return nil
    }.value
    lastAgentMessage = preview
  }

  /// Resolve the Worktree value that backs this session — used to drive
  /// `SingleSessionTerminalView` / `manager.state(for:)`.
  ///
  /// CRITICAL: the returned `.id` is always `session.worktreeID` verbatim,
  /// never a `repository.worktrees` record's id. `WorktreeTerminalManager`
  /// keys its `states` dictionary by `worktree.id`, and tabs were originally
  /// registered under `session.worktreeID`. If we returned a supacode-
  /// discovered record whose id was normalized differently (trailing slash,
  /// etc.), `state(for:)` would lazily create a fresh empty state under the
  /// mismatched key — the view would render "Terminal no longer running"
  /// even though the real tab exists under the session's own key.
  ///
  /// Returns nil when the terminal manager has no tab for this session —
  /// the detached/resume UI takes over in that case.
  private func resolveWorktree() -> Worktree? {
    let tabID = TerminalTabID(rawValue: session.id)
    guard terminalManager.sessionTabExists(worktreeID: session.worktreeID, tabID: tabID) else {
      return nil
    }
    let url = URL(fileURLWithPath: session.worktreeID).standardizedFileURL
    let repo = repositories[id: session.repositoryID]
    let discovered = repo?.worktrees.first(where: { $0.id == session.worktreeID })
    return Worktree(
      id: session.worktreeID,
      name: discovered?.name ?? url.lastPathComponent,
      detail: discovered?.detail ?? "",
      workingDirectory: discovered?.workingDirectory ?? url,
      repositoryRootURL: repo?.rootURL.standardizedFileURL ?? url,
      createdAt: discovered?.createdAt,
      branch: discovered?.branch
    )
  }
}

/// Shared visual for the full-screen header's icon-button cluster
/// (git-GUI, quick-diff, split, info). Uniform padding + a subtle
/// rounded background that lights up on hover, so the whole row reads
/// as one affordance group.
private struct HeaderIconStyle: ViewModifier {
  @State private var isHovered = false

  func body(content: Content) -> some View {
    content
      .foregroundStyle(.secondary)
      .padding(.horizontal, 6)
      .padding(.vertical, 4)
      .background(
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(Color.primary.opacity(isHovered ? 0.12 : 0))
      )
      .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
      .onHover { isHovered = $0 }
      .animation(.easeOut(duration: 0.12), value: isHovered)
  }
}

/// Variant of `HeaderIconStyle` that lets the caller pick the foreground
/// tint — used by the auto-observer button so it can switch between the
/// inactive secondary tone and the accent-color "active" tone without
/// losing the shared hover background.
private struct HeaderIconTintStyle: ViewModifier {
  let tint: Color
  @State private var isHovered = false

  func body(content: Content) -> some View {
    content
      .foregroundStyle(tint)
      .padding(.horizontal, 6)
      .padding(.vertical, 4)
      .background(
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(Color.primary.opacity(isHovered ? 0.12 : 0))
      )
      .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
      .onHover { isHovered = $0 }
      .animation(.easeOut(duration: 0.12), value: isHovered)
  }
}

/// Isolated diff toolbar button so periodic `git status --porcelain` polling
/// only invalidates this button (never `FullScreenTerminalView` or its live
/// Ghostty terminal surface) and pauses while the app is inactive.
private struct FullScreenDiffButton: View {
  let sessionID: AgentSession.ID
  let workspacePath: String
  @Binding var gitGuiApp: String
  @Binding var isQuickDiffPresented: Bool
  @Binding var isEditingGitGuiApp: Bool
  @Binding var gitGuiAppDraft: String
  let gitGuiPresets: [String]
  let openInGitGui: (URL) -> Void

  @State private var uncommittedChangeCount: Int?
  @Environment(\.scenePhase) private var scenePhase
  @Dependency(GitClientDependency.self) private var gitClient

  private static let diffStatusRefreshInterval: Duration = .seconds(15)

  var body: some View {
    let url = URL(fileURLWithPath: workspacePath)
    Button {
      isQuickDiffPresented = true
    } label: {
      ZStack(alignment: .topTrailing) {
        Image(systemName: "plus.forwardslash.minus")
          .font(.system(size: 13, weight: .medium))
        if hasUncommittedChanges {
          Circle()
            .fill(.orange)
            .frame(width: 6, height: 6)
            .offset(x: 3, y: -3)
            .accessibilityHidden(true)
        }
      }
      .modifier(HeaderIconTintStyle(tint: hasUncommittedChanges ? .orange : .secondary))
      .accessibilityLabel("Open diff")
      .accessibilityValue(diffStatusAccessibilityValue)
    }
    .buttonStyle(.plain)
    .help(openDiffHelpText)
    .task(id: "\(sessionID)#\(workspacePath)#\(scenePhase == .active)") {
      guard scenePhase == .active else { return }
      await refreshUncommittedChangeCountLoop(worktreeURL: url)
    }
    .contextMenu {
      Section("Open diff in") {
        Button {
          isQuickDiffPresented = true
        } label: {
          Label("Built-in Quick Diff (⌘⇧D)", systemImage: "plus.forwardslash.minus")
        }
        Divider()
        ForEach(gitGuiPresets, id: \.self) { preset in
          Button {
            gitGuiApp = preset
            openInGitGui(url)
          } label: {
            if preset == gitGuiApp {
              Label(preset, systemImage: "checkmark")
            } else {
              Text(preset)
            }
          }
        }
        Divider()
        Button("Set Custom App…") {
          gitGuiAppDraft = gitGuiApp
          isEditingGitGuiApp = true
        }
      }
    }
    .sheet(isPresented: $isQuickDiffPresented) {
      QuickDiffSheet(
        worktreeURL: url,
        onDismiss: { isQuickDiffPresented = false }
      )
    }
    .alert("Git GUI app", isPresented: $isEditingGitGuiApp) {
      TextField("App name", text: $gitGuiAppDraft)
      Button("Cancel", role: .cancel) {}
      Button("Save") {
        let trimmed = gitGuiAppDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { gitGuiApp = trimmed }
      }
    } message: {
      Text("Name of the macOS app to launch (as it appears in /Applications). Used with `open -a`.")
    }
  }

  private var hasUncommittedChanges: Bool {
    (uncommittedChangeCount ?? 0) > 0
  }

  private var openDiffHelpText: String {
    guard let uncommittedChangeCount else {
      return "Open diff (⌘⇧D · right-click for external apps)"
    }
    guard uncommittedChangeCount > 0 else {
      return "Open diff (working tree clean · ⌘⇧D · right-click for external apps)"
    }
    let noun = uncommittedChangeCount == 1 ? "change" : "changes"
    return "Open diff (\(uncommittedChangeCount) uncommitted \(noun) · ⌘⇧D · right-click for external apps)"
  }

  private var diffStatusAccessibilityValue: String {
    guard let uncommittedChangeCount else { return "Git status unknown" }
    guard uncommittedChangeCount > 0 else { return "No uncommitted changes" }
    let noun = uncommittedChangeCount == 1 ? "change" : "changes"
    return "\(uncommittedChangeCount) uncommitted \(noun)"
  }

  private func refreshUncommittedChangeCountLoop(worktreeURL: URL) async {
    while !Task.isCancelled {
      await refreshUncommittedChangeCount(worktreeURL: worktreeURL)
      do {
        try await Task.sleep(for: Self.diffStatusRefreshInterval)
      } catch {
        return
      }
    }
  }

  private func refreshUncommittedChangeCount(worktreeURL: URL) async {
    do {
      let output = try await gitClient.statusPorcelain(worktreeURL)
      guard !Task.isCancelled else { return }
      let count = PorcelainStatusParser.parse(output).count
      if uncommittedChangeCount != count {
        uncommittedChangeCount = count
      }
    } catch {
      guard !Task.isCancelled else { return }
      if uncommittedChangeCount != nil {
        uncommittedChangeCount = nil
      }
    }
  }
}

/// Leaf host for `SessionReferenceSummaryChips` in the full-screen header.
/// Owns `@Shared(.linearInbox)` so inbox refreshes only re-evaluate the
/// ticket chip instead of invalidating `FullScreenTerminalView` and its live
/// terminal container.
private struct FullScreenReferenceChipsHost: View {
  let repositoryID: String
  let references: [SessionReference]
  let onPullRequestsPopoverOpened: (() -> Void)?
  let onRefreshPullRequests: (() -> Void)?
  let isRefreshingPullRequests: Bool
  let onRemoveReference: ((SessionReference) -> Void)?
  let prReferenceSnapshots: [String: PullRequestSnapshot]
  let actionablePullRequestKey: String?
  let pullRequestOwnership: PullRequestOwnershipChipContext
  let parts: SessionReferenceSummaryChips.Parts

  @Shared(.linearInbox) private var inboxTickets: [String: [LinearTicket]] = [:]

  var body: some View {
    SessionReferenceSummaryChips(
      references: references,
      onPullRequestsPopoverOpened: onPullRequestsPopoverOpened,
      onRefreshPullRequests: onRefreshPullRequests,
      isRefreshingPullRequests: isRefreshingPullRequests,
      onRemoveReference: onRemoveReference,
      prReferenceSnapshots: prReferenceSnapshots,
      actionablePullRequestKey: actionablePullRequestKey,
      pullRequestOwnership: pullRequestOwnership,
      ticketPreviewSource: inboxTickets[repositoryID] ?? [],
      parts: parts,
      foldsRelatedTicketsIntoPreview: true
    )
  }
}
