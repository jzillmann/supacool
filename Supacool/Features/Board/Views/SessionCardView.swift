import ComposableArchitecture
import SwiftUI

/// A single card on the Matrix Board representing one `AgentSession`.
/// Status is passed in as a `Status` value so the caller (BoardView) can
/// derive it from the terminal manager and bucket cards into sections.
struct SessionCardView: View {
  let session: AgentSession
  let repositoryName: String?
  var pullRequest: GithubPullRequest?
  let status: BoardSessionStatus
  var serverLifecycle: BoardFeature.ServerLifecycleViewState?
  var onServerLifecycleRefresh: (() -> Void)?
  var onServerLifecycleStart: (() -> Void)?
  var onServerLifecycleStop: (() -> Void)?
  /// True for Standby (formerly "Park as Active"): the user parked this
  /// session with intent to come back to it. Persisted on the session,
  /// so after a crash/relaunch the card still reads as Standby even
  /// though no live PTY/tab exists yet.
  var isActiveParked: Bool = false
  var debugLinkTitle: String?
  var onDebugLinkTap: (() -> Void)?
  let onTap: () -> Void
  let onRemove: () -> Void
  var onRename: (() -> Void)?
  var onTogglePriority: (() -> Void)?
  /// Sets the session's manual status override. Pass `nil` to clear.
  var onSetStatusOverride: ((BoardSessionStatus?) -> Void)?
  var onRerun: (() -> Void)?
  var onResume: (() -> Void)?
  /// Resume without setting the focused session — used by the dormant-card
  /// hover play icon so the user stays on the dashboard.
  var onResumeInPlace: (() -> Void)?
  var onResumePicker: (() -> Void)?
  var onResumeSelected: (() -> Void)?
  var selectedResumeCount: Int = 0
  var selectedPickerResumeCount: Int = 0
  var onPark: (() -> Void)?
  var onParkActive: (() -> Void)?
  var onUnpark: (() -> Void)?
  /// Park/Standby with a wake-up time (see `SnoozeOption`).
  var onSnooze: ((SnoozeOption) -> Void)?
  /// How many cards Park / Standby / Snooze / Remove act on — more than one
  /// when this card is part of a multi-selection.
  var menuCounts = SelectionMenuCounts()
  var onAutoObserverToggle: (() -> Void)?
  var onAutoObserverPromptChanged: ((String) -> Void)?
  var onAutoObserverRunNow: (() -> Void)?
  /// Explicitly armed, bounded PR review-loop controls. The reviewer runs
  /// in a real auxiliary terminal but stays collapsed behind this control.
  var onStartReviewLoop: (() -> Void)?
  var onOpenReviewLoopReviewer: (() -> Void)?
  var onDiagnoseReviewLoop: (() -> Void)?
  var onChooseReviewDecision: ((ReviewDecisionChoice) -> Void)?
  var onStopReviewLoop: (() -> Void)?
  /// Right-click → "Debug session…" — opens the debug sheet that spawns
  /// a fresh agent in the supacool repo primed with this session's
  /// trace JSONL.
  var onDebug: (() -> Void)?
  /// Fires once on first appearance so the board reducer can run the
  /// reference scanner (Linear ticket ids, GitHub PR URLs in the
  /// session's transcript).
  var onAppear: (() -> Void)?
  /// Called when the PR reference popover opens so visible PR states get
  /// a cache-throttled refresh without adding extra chrome to the popover.
  var onReferencesPopoverOpened: (() -> Void)?
  /// Manual, unthrottled PR refresh from the popover's refresh button.
  var onRefreshPullRequests: (() -> Void)?
  /// True while any of this session's PRs is being fetched.
  var isRefreshingPullRequests = false
  /// Unlink a wrongly-associated Linear ticket / GitHub PR reference.
  var onRemoveReference: ((SessionReference) -> Void)?
  /// Manually link a work item: the raw text (a pasted PR URL or a typed
  /// ticket id) is parsed by the board reducer and merged into the session's
  /// references.
  var onAddReference: ((String) -> Void)?
  /// This session's owner/watcher role per PR plus the ownership verbs.
  /// Watched PRs (another session owns them) are kept out of ball-court
  /// triage, and their chips warn until the user confirms or moves ownership.
  var pullRequestOwnership = PullRequestOwnershipChipContext()
  /// Latest checks/Greptile snapshot per PR reference (dedupeKey), from
  /// `BoardFeature.State.prReferenceSnapshots`. Callers pass the subset
  /// for this session's references so unrelated PR updates don't re-render
  /// every card.
  var prReferenceSnapshots: [String: PullRequestSnapshot] = [:]
  /// All session groups (from `BoardFeature.State.sessionGroups`), so the
  /// card's context menu can show per-group membership toggles. Small array;
  /// passed whole.
  var sessionGroups: [SessionGroup] = []
  /// Toggle this session's membership in a group (add if absent, remove if
  /// present). Removing the last member deletes the group.
  var onToggleGroupMembership: ((SessionGroup.ID) -> Void)?
  /// Create a new group seeded with this session, named by the prompt.
  var onPinToNewGroup: ((String) -> Void)?

  /// Fixed, uniform card height shared by every board card in both the grid
  /// and carousel layouts. Tightened to hug the *common* card — header +
  /// two-line title + one reference-chip row + footer — so lean cards don't
  /// show a dead gap. The rare content-heavy card (an extra PR-status or
  /// debug-link row) overflows and has its footer trimmed by the card's
  /// `.clipShape`; that's the deliberate trade for perfectly uniform cards.
  static let cardHeight: CGFloat = 150

  @State private var isHovered: Bool = false
  @State private var isInfoPopoverShown: Bool = false
  @State private var isAutoObserverPopoverShown: Bool = false
  @State private var isAddLinkPromptShown: Bool = false
  @State private var addLinkText: String = ""
  @State private var isPinToGroupPromptShown: Bool = false
  @State private var newGroupName: String = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        AgentIconView(agent: session.agent, size: 12)
          .help(AgentType.displayName(for: session.agent))
        if session.agent != nil {
          sessionIDIndicator
        }
        if let onTogglePriority {
          priorityButton(action: onTogglePriority)
        }
        if nonReviewAuxiliaryCount > 0 {
          compositionPill
        }
        Spacer()
        if reviewLoopShown != nil || canStartReviewLoop {
          ReviewLoopControl(
            state: reviewLoopShown,
            isPartial: session.isReviewLoopPartial(excluding: pullRequestOwnership.watchedKeys),
            canStart: canStartReviewLoop,
            startSubject: session.reviewablePullRequestsLabel(excluding: pullRequestOwnership.watchedKeys),
            onStart: { onStartReviewLoop?() },
            onOpenReviewer: { onOpenReviewLoopReviewer?() },
            onDiagnose: { onDiagnoseReviewLoop?() },
            onChoose: { choice in onChooseReviewDecision?(choice) },
            onStop: { onStopReviewLoop?() }
          )
        }
        infoButton
        if onAutoObserverToggle != nil {
          autoObserverButton
        }
        if let prReason, showsReasonChip {
          PRReasonChip(ball: prReason, pullRequestNumber: prReasonPullRequestNumber)
        }
        statusChip
      }

      // The ticket chip below already names the ticket, so don't repeat it.
      Text(session.titleBesideTicketChip)
        .font(.headline)
        .lineLimit(2, reservesSpace: true)
        .foregroundStyle(.primary)

      if let debugLinkTitle, let onDebugLinkTap {
        debugLinkChip(title: debugLinkTitle, onTap: onDebugLinkTap)
      }

      if let model = PullRequestStatusModel(pullRequest: pullRequest) {
        pullRequestStatus(model)
      }

      if !session.references.isEmpty {
        referenceChips
      }

      Spacer(minLength: 0)

      footer
    }
    .padding(14)
    // Uniform card size. Width is pinned by the board layout (280pt); height
    // is fixed here so every card is identical and the grid/rail can't
    // mis-reconcile variable frames (the old `minHeight` let each card size to
    // its content, which fed the lazy-carousel overlap/clip glitches). The
    // optional meta rows (debug-link, PR-status, references) are all single
    // line — `Spacer(minLength: 0)` pins the footer to the bottom, and the
    // card's `.clipShape` (below) trims the rare over-tall card gracefully.
    .frame(
      maxWidth: .infinity,
      minHeight: Self.cardHeight,
      maxHeight: Self.cardHeight,
      alignment: .topLeading
    )
    .background {
      cardShape
        .fill(cardBackground)
        .shadow(
          color: session.isPriority ? priorityColor.opacity(isHovered ? 0.24 : 0.16) : .clear,
          radius: session.isPriority ? 10 : 0,
          y: session.isPriority ? 4 : 0
        )
        .shadow(
          color: checksGlowColor.opacity(isHovered ? 0.55 : 0.40),
          radius: checksGlowColor == .clear ? 0 : 12,
          y: 0
        )
    }
    .overlay {
      cardShape
        .strokeBorder(cardBorderColor, lineWidth: cardBorderWidth)
        .allowsHitTesting(false)
    }
    .overlay {
      if isDormant {
        CrackedGlassOverlay(seed: crackSeed, intensity: crackIntensity)
      }
    }
    .clipShape(cardShape)
    .contentShape(cardShape)
    // The card hosts its own info/unpark buttons, so a giant outer Button
    // makes macOS click routing flaky. Keep the card tap as a gesture instead.
    .onTapGesture(perform: onTap)
    .accessibilityAddTraits(.isButton)
    .overlay {
      // Show the hover overlay for ANY dormant card — parked, idle (detached),
      // interrupted, or disconnected. The play icon (when available) resumes
      // the session in place; the info icon routes through `onTap` (i.e.
      // focusSession → FullScreenTerminalView) for the full detail view with
      // Rerun / Resume via Picker / Last response preview.
      if isDormant, isHovered {
        dormantHoverOverlay(onPlay: dormantPlayAction, onInfo: onTap)
      }
    }
    .animation(.spring(response: 0.28, dampingFraction: 0.86), value: status)
    .onHover { isHovered = $0 }
    .task(id: session.id) {
      onAppear?()
    }
    .contextMenu {
      if let onResumeSelected {
        Button(
          selectedResumeTitle,
          systemImage: "play.circle.fill",
          action: onResumeSelected
        )
        .help(selectedResumeHelp)
        Divider()
      }
      if let onRename {
        Button("Rename…", systemImage: "pencil", action: onRename)
        Divider()
      }
      if let onTogglePriority {
        Button(
          session.isPriority ? "Remove Priority" : "Mark as Priority",
          systemImage: session.isPriority ? "flag.slash" : "flag.fill",
          action: onTogglePriority
        )
        Divider()
      }
      if let onSetStatusOverride {
        // Deliberately NOT a nested `Menu`. The board body is wired to live
        // terminal state, so this builder re-runs constantly; every re-run
        // re-populates the NSMenu and collapses any open submenu — which
        // yanked "Set Status" out from under the cursor mid-travel. An inline
        // Picker renders as a flat labelled section: nothing to collapse, and
        // the active override is visible without opening anything.
        Picker(
          "Set Status",
          selection: Binding(
            get: { session.manualStatusOverride },
            set: { onSetStatusOverride($0) }
          )
        ) {
          Label("Automatic", systemImage: "circle.dashed")
            .tag(BoardSessionStatus?.none)
          Label(
            BoardSessionStatus.inProgress.label,
            systemImage: BoardSessionStatus.inProgress.systemImage
          )
          .tag(BoardSessionStatus?.some(.inProgress))
          Label(
            BoardSessionStatus.waitingOnMe.label,
            systemImage: BoardSessionStatus.waitingOnMe.systemImage
          )
          .tag(BoardSessionStatus?.some(.waitingOnMe))
          Label(
            BoardSessionStatus.awaitingInput.label,
            systemImage: BoardSessionStatus.awaitingInput.systemImage
          )
          .tag(BoardSessionStatus?.some(.awaitingInput))
          Label(
            BoardSessionStatus.waitingForChecks.label,
            systemImage: BoardSessionStatus.waitingForChecks.systemImage
          )
          .tag(BoardSessionStatus?.some(.waitingForChecks))
        }
        .pickerStyle(.inline)
        Divider()
      }
      if let onResume {
        Button("Resume Session", systemImage: "play.circle", action: onResume)
      }
      if let onResumePicker {
        Button("Resume via Picker…", systemImage: "play.circle", action: onResumePicker)
      }
      if let onRerun {
        Button("Rerun with Same Prompt", systemImage: "arrow.clockwise", action: onRerun)
      }
      if let onPark {
        Button(
          SelectionMenuCounts.label("Park", count: menuCounts.park),
          systemImage: "parkingsign",
          action: onPark
        )
      }
      if let onParkActive {
        Button(
          SelectionMenuCounts.label("Standby", count: menuCounts.standby),
          systemImage: "bolt.circle",
          action: onParkActive
        )
      }
      if let onUnpark {
        Button("Unpark", systemImage: "play.circle", action: onUnpark)
      }
      if let onSnooze {
        // A labelled section, not a nested `Menu` — see the Set Status note
        // above for why a submenu collapses mid-travel here.
        if onResume != nil || onResumePicker != nil || onRerun != nil
          || onPark != nil || onParkActive != nil || onUnpark != nil
        {
          Divider()
        }
        Section(SnoozeOption.menuTitle(count: menuCounts.snooze)) {
          ForEach(SnoozeOption.allCases) { option in
            Button(option.label, systemImage: option.systemImage) { onSnooze(option) }
          }
        }
      }
      if onResume != nil || onResumePicker != nil || onRerun != nil
        || onPark != nil || onParkActive != nil || onUnpark != nil || onSnooze != nil
      {
        Divider()
      }
      if let onDebug {
        Button("Debug session…", systemImage: "ladybug", action: onDebug)
        Divider()
      }
      if session.reviewLoop == nil, canStartReviewLoop, let onStartReviewLoop {
        Button("Start Review Loop", systemImage: "arrow.triangle.2.circlepath", action: onStartReviewLoop)
        Divider()
      } else if session.reviewLoop != nil {
        if canStartReviewLoop, let onStartReviewLoop {
          Button(
            "New Review Loop on \(session.reviewablePullRequestsLabel(excluding: pullRequestOwnership.watchedKeys))",
            systemImage: "arrow.counterclockwise",
            action: onStartReviewLoop
          )
        }
        if let onOpenReviewLoopReviewer {
          Button("Open Reviewer", systemImage: "eye", action: onOpenReviewLoopReviewer)
        }
        if let onStopReviewLoop {
          Button("Stop Review Loop", systemImage: "stop.circle", action: onStopReviewLoop)
        }
        Divider()
      }
      if onAddReference != nil {
        Button("Add link…", systemImage: "link.badge.plus") {
          addLinkText = ""
          isAddLinkPromptShown = true
        }
        Divider()
      }
      if onPinToNewGroup != nil {
        // Flat buttons, never a nested `Menu` — see the Set Status note above
        // for why a submenu collapses mid-travel here. Existing groups render
        // as membership toggles; "New Tag…" opens a name prompt.
        ForEach(sessionGroups) { group in
          Button {
            onToggleGroupMembership?(group.id)
          } label: {
            Label(
              group.name,
              systemImage: group.contains(session.id) ? "tag.fill" : "tag"
            )
          }
        }
        Button("New Tag…", systemImage: "tag.badge.plus") {
          newGroupName = ""
          isPinToGroupPromptShown = true
        }
        Divider()
      }
      Button(
        SelectionMenuCounts.label("Remove", count: menuCounts.remove),
        systemImage: "trash",
        role: .destructive,
        action: onRemove
      )
    }
    .alert("Link a work item", isPresented: $isAddLinkPromptShown) {
      TextField("Ticket id or GitHub PR URL", text: $addLinkText)
      Button("Cancel", role: .cancel) {}
      Button("Add") {
        onAddReference?(addLinkText)
      }
    } message: {
      Text("Paste a GitHub pull-request URL or type a ticket id (e.g. CEN-1234) to attach it to this session.")
    }
    .alert("New tag", isPresented: $isPinToGroupPromptShown) {
      TextField("Tag name", text: $newGroupName)
      Button("Cancel", role: .cancel) {}
      Button("Create") {
        onPinToNewGroup?(newGroupName)
      }
    } message: {
      Text("Tag this session. Filter the board by tag, flip between tagged sessions with ⌘⌥. , or shelve a tag.")
    }
  }

  private var canStartReviewLoop: Bool {
    onStartReviewLoop != nil && session.canStartReviewLoop(excluding: pullRequestOwnership.watchedKeys)
  }

  /// The loop the review control shows; nil when a passed loop is spent,
  /// so the start control offers a fresh review of the new PRs instead.
  private var reviewLoopShown: ReviewLoopState? {
    session.isReviewLoopSpent(excluding: pullRequestOwnership.watchedKeys) ? nil : session.reviewLoop
  }

  private func priorityButton(action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: session.isPriority ? "flag.fill" : "flag")
        .font(.caption)
        .foregroundStyle(session.isPriority ? priorityColor : .secondary)
        .accessibilityLabel(session.isPriority ? "Remove priority" : "Mark session as priority")
    }
    .buttonStyle(.plain)
    .help(
      session.isPriority
        ? "Priority session - click to remove priority"
        : "Mark session as priority"
    )
  }

  /// Small ⓘ button on the card header that shows the session's initial
  /// config (prompt, agent, repo, worktree, etc.). Uses `.popover` so the
  /// click doesn't fall through to the card's `onTap` (which would enter
  /// the full-screen terminal).
  private var infoButton: some View {
    Button {
      isInfoPopoverShown.toggle()
    } label: {
      Image(systemName: "info.circle")
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Show session details")
    }
    .buttonStyle(.plain)
    .help("Show session details")
    .popover(isPresented: $isInfoPopoverShown, arrowEdge: .top) {
      SessionInfoPopover(
        session: session,
        repositoryName: repositoryName,
        worktreeLabel: nil,
        onRerun: onRerun
      )
    }
  }

  /// Robot button that opens the Auto-Observer configuration popover.
  /// Glows in accent color when the observer is active.
  private var autoObserverButton: some View {
    Button {
      isAutoObserverPopoverShown.toggle()
    } label: {
      Image(systemName: "sparkles")
        .font(.caption)
        .foregroundStyle(session.autoObserver ? Color.accentColor : Color.secondary)
        .accessibilityLabel(
          session.autoObserver ? "Auto-responder is on — configure" : "Configure auto-responder"
        )
    }
    .buttonStyle(.plain)
    .help("Auto-responder: auto-answer obvious prompts (click to configure)")
    .popover(isPresented: $isAutoObserverPopoverShown, arrowEdge: .top) {
      AutoObserverPopover(
        session: session,
        onToggle: { onAutoObserverToggle?() },
        onPromptChanged: { onAutoObserverPromptChanged?($0) },
        onRunNow: { onAutoObserverRunNow?() }
      )
    }
  }

  /// Compact auxiliary-terminal pill. The review-loop terminal has its own
  /// progress control and is deliberately excluded so the card does not
  /// describe one background reviewer twice.
  private var compositionPill: some View {
    let count = nonReviewAuxiliaryCount
    return HStack(spacing: 2) {
      Image(systemName: "terminal.fill")
        .font(.system(size: 9, weight: .semibold))
        .accessibilityLabel("Auxiliary terminals")
      Text("+\(count)")
        .font(.caption2.weight(.semibold).monospacedDigit())
    }
    .foregroundStyle(.secondary)
    .padding(.horizontal, 5)
    .padding(.vertical, 1)
    .background(Color.secondary.opacity(0.12))
    .clipShape(Capsule())
    .help("\(count) other terminal\(count == 1 ? "" : "s") in this session")
  }

  private var nonReviewAuxiliaryCount: Int {
    let reviewerID = session.reviewLoop?.reviewerTerminalID
    return session.auxiliaryTerminals.count { $0.id != reviewerID }
  }

  /// Small bookmark glyph signalling whether the agent's native session id
  /// has been captured yet. Filled+green when captured (one-click resume
  /// is available); outlined+tertiary when not (resume will need the
  /// agent's own picker). Only meaningful for agent sessions.
  @ViewBuilder
  private var sessionIDIndicator: some View {
    let captured = BoardResumeEligibility.hasCapturedNativeSessionID(session)
    Image(systemName: captured ? "bookmark.fill" : "bookmark")
      .font(.caption2)
      .foregroundStyle(sessionIDIndicatorColor(captured: captured))
      .accessibilityLabel(
        captured ? "Session id captured" : "No session id captured yet"
      )
      .help(
        captured
          ? "Session id captured — resume is one click"
          : "No session id captured yet — resume will open the agent's picker"
      )
  }

  private var selectedResumeTitle: String {
    let noun = selectedResumeCount == 1 ? "Session" : "Sessions"
    guard selectedPickerResumeCount > 0 else {
      return "Resume \(selectedResumeCount) Selected \(noun)"
    }
    return "Resume \(selectedResumeCount) Selected \(noun) (\(selectedPickerResumeCount) via Picker)"
  }

  private var selectedResumeHelp: String {
    guard selectedPickerResumeCount > 0 else {
      return "Resume the selected sessions with captured session ids."
    }
    let noun = selectedPickerResumeCount == 1 ? "session" : "sessions"
    return "Resume captured sessions directly; open the agent picker for "
      + "\(selectedPickerResumeCount) selected \(noun) without a captured id."
  }

  private func sessionIDIndicatorColor(captured: Bool) -> Color {
    if captured { return .green }
    return isDormant ? .orange : Color.secondary.opacity(0.6)
  }

  /// Resume action for the hover play icon. Only set when the caller can
  /// guarantee an in-place resume (no navigation to the full-screen view),
  /// so the dashboard stays put. When nil the play icon is hidden — only
  /// the info icon stays, so the user can still drop into the detail view
  /// for Rerun / Resume via Picker.
  private var dormantPlayAction: (() -> Void)? {
    onResumeInPlace
  }

  /// Shown on hover for any dormant card — a play icon that resumes the
  /// session in place (when possible), and an info icon that opens the
  /// detail view with Rerun / Resume via Picker / Last response preview.
  private func dormantHoverOverlay(
    onPlay: (() -> Void)?,
    onInfo: @escaping () -> Void
  ) -> some View {
    ZStack {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(.background.opacity(0.55))
      HStack(spacing: 24) {
        if let onPlay {
          dormantHoverButton(
            systemImage: "play.circle.fill",
            help: "Resume session",
            action: onPlay
          )
        }
        dormantHoverButton(
          systemImage: "info.circle.fill",
          help: "Open session details",
          action: onInfo
        )
      }
    }
    .transition(.opacity)
  }

  private func dormantHoverButton(
    systemImage: String,
    help: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: 44, weight: .semibold))
        .foregroundStyle(.primary, .background)
        .symbolRenderingMode(.palette)
        .accessibilityLabel(help)
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private var footer: some View {
    HStack(spacing: 8) {
      SessionCardFootprintBadge(sessionID: session.id)
      // Lives in the footer, not the header: the header row already carries the
      // status/reason chips and was overflowing on PR-backed cards.
      if let serverLifecycle {
        serverLifecycleChip(serverLifecycle)
      }
      ForEach(sessionGroups.filter { $0.contains(session.id) }) { tag in
        HStack(spacing: 2) {
          Image(systemName: tag.shelves ? "archivebox" : "tag")
            .accessibilityHidden(true)
          Text(tag.name)
            .lineLimit(1)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      Text(relativeTimestamp)
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
  }

  private var snoozeWakeDate: Date? {
    guard session.parked else { return nil }
    return session.parkedUntil
  }

  /// "Snoozed · Tue 09:00" while a wake-up is pending, else the plain status.
  private var statusChipLabel: String {
    guard let wakeAt = snoozeWakeDate else { return status.label }
    let format: Date.FormatStyle =
      Calendar.current.isDateInToday(wakeAt)
      ? .dateTime.hour().minute()
      : .dateTime.weekday(.abbreviated).hour().minute()
    return "Snoozed · \(wakeAt.formatted(format))"
  }

  private var snoozeTooltip: String? {
    snoozeWakeDate.map { "Returns to the board \($0.formatted(date: .complete, time: .shortened))" }
  }

  private var statusChip: some View {
    HStack(spacing: 4) {
      Image(systemName: status.systemImage)
        .font(.caption2)
        .accessibilityHidden(true)
      Text(statusChipLabel)
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
    }
    .help(snoozeTooltip ?? "")
    .foregroundStyle(status.color)
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(status.color.opacity(0.12))
    .clipShape(Capsule())
    // Height stays intrinsic, but the label can truncate horizontally when the
    // header is crowded. A hard `.fixedSize()` here let the status + reason
    // chips sum past the card's 280pt width; the card then overflowed its grid
    // column and ate the gap to its neighbor (cards visibly touching). The
    // higher layout priority keeps the primary status whole so the reason chip
    // yields first.
    .fixedSize(horizontal: false, vertical: true)
    .layoutPriority(1)
  }

  /// The most urgent "ball is in your court" reason across this session's PR
  /// references, derived from the cached snapshots. Drives the reason chip so
  /// the Waiting-on-Me pool self-triages (CI failed / changes requested /
  /// draft / …) instead of being an undifferentiated pile. A low Greptile
  /// score and a ready-to-merge PR are excluded — both already ride on the PR
  /// chip's own badge ("N/5", green check) rather than as a second, detached
  /// pill.
  private var prReason: PRBallState? {
    prReferenceSnapshots.standaloneReason(for: session, excluding: pullRequestOwnership.watchedKeys)
  }

  /// `dedupeKey` of the PR the triage reason belongs to. Steers the collapsed
  /// stack chip so it features that PR — otherwise the chip can paint a
  /// *different* PR's green "✓ 5/5" right next to a red "2 checks failed" pill,
  /// with nothing on the card saying they're two different PRs. Ungated by
  /// `showsReasonChip`: featuring the PR that most needs the user is the better
  /// default even on a card that shows no pill.
  private var actionablePullRequestKey: String? {
    prReferenceSnapshots.actionableReference(for: session, excluding: pullRequestOwnership.watchedKeys)?.dedupeKey
  }

  /// PR number to stamp on the reason pill, so "2 checks failed" says *which*
  /// PR failed. Only on sessions holding more than one PR — with a single PR
  /// there's nothing to confuse it with, and the header is width-constrained.
  private var prReasonPullRequestNumber: Int? {
    guard session.references.count(where: { $0.isPullRequestReference }) > 1,
      let key = actionablePullRequestKey,
      let reference = session.references.first(where: { $0.dedupeKey == key }),
      case .pullRequest(_, _, let number, _, _) = reference
    else { return nil }
    return number
  }

  /// Don't annotate cards whose agent is actively working or just starting —
  /// the PR reason only matters once the ball is back with the user.
  private var showsReasonChip: Bool {
    switch status {
    case .inProgress, .fresh, .parked: false
    case .waitingOnMe, .awaitingInput, .waitingForChecks, .detached, .interrupted, .disconnected:
      true
    }
  }

  private func serverLifecycleChip(_ lifecycle: BoardFeature.ServerLifecycleViewState) -> some View {
    HStack(spacing: 4) {
      serverLifecycleStatusChip(lifecycle)
      ServerEndpointLinkChip(endpoints: lifecycle.linkableEndpoints)
    }
  }

  private func serverLifecycleStatusChip(_ lifecycle: BoardFeature.ServerLifecycleViewState) -> some View {
    Button {
      switch lifecycle.status {
      case .running:
        onServerLifecycleStop?()
      case .stopped:
        onServerLifecycleStart?()
      case .unknown, .failed:
        onServerLifecycleRefresh?()
      case .checking, .starting, .stopping:
        break
      }
    } label: {
      HStack(spacing: 4) {
        Image(systemName: lifecycle.status.systemImage)
          .font(.caption2)
          .accessibilityHidden(true)
        Text(lifecycle.status.label)
          .font(.caption2.weight(.semibold))
          .lineLimit(1)
      }
      .foregroundStyle(serverLifecycleColor(lifecycle.status))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(serverLifecycleColor(lifecycle.status).opacity(0.12))
      .clipShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(lifecycle.status.isBusy)
    .help(lifecycle.tooltip)
    // Truncatable for the same reason as the status/reason chips: a wide label
    // must not push the card past its column and collapse the neighbor gap.
    .fixedSize(horizontal: false, vertical: true)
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

  /// Inline chips for parsed work references. Keeps the obvious Linear
  /// ticket visible and collapses multiple PRs into a stacked dropdown chip.
  private var referenceChips: some View {
    SessionReferenceSummaryChips(
      references: session.references,
      onPullRequestsPopoverOpened: onReferencesPopoverOpened,
      onRefreshPullRequests: onRefreshPullRequests,
      isRefreshingPullRequests: isRefreshingPullRequests,
      onRemoveReference: onRemoveReference,
      onAddLink: onAddReference == nil
        ? nil
        : {
          addLinkText = ""
          isAddLinkPromptShown = true
        },
      prReferenceSnapshots: prReferenceSnapshots,
      actionablePullRequestKey: actionablePullRequestKey,
      pullRequestOwnership: pullRequestOwnership
    )
  }

  private func pullRequestStatus(_ model: PullRequestStatusModel) -> some View {
    PullRequestStatusButton(model: model)
      .font(.caption)
      .lineLimit(1)
  }

  private func debugLinkChip(title: String, onTap: @escaping () -> Void) -> some View {
    Button(action: onTap) {
      HStack(spacing: 4) {
        Image(systemName: "ladybug.fill")
          .font(.caption2)
          .accessibilityHidden(true)
        Text(title)
          .font(.caption2.weight(.medium))
          .lineLimit(1)
      }
      .foregroundStyle(Color.pink)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color.pink.opacity(0.12))
      .clipShape(Capsule())
    }
    .buttonStyle(.plain)
    .help("Jump to linked debug/source session")
  }

  private var cardShape: some InsettableShape {
    RoundedRectangle(cornerRadius: 10, style: .continuous)
  }

  /// Cards whose underlying PTY/tab isn't alive right now. Renders
  /// with a frosted "cracked glass" overlay so the board communicates
  /// dormancy at a glance. Standby cards (formerly "Park as Active") render
  /// full-strength because the user explicitly intends to come back to them —
  /// even post-crash, when the tab itself is no longer alive.
  private var isDormant: Bool {
    if isActiveParked { return false }
    switch status {
    case .detached, .interrupted, .parked, .disconnected: return true
    default: return false
    }
  }

  /// Parked is explicit user intent — full strength. The three
  /// involuntary "tab died" states get a slightly lighter touch so
  /// they feel accidental rather than deliberate.
  private var crackIntensity: Double {
    status == .parked ? 1.0 : 0.85
  }

  /// Derive a stable 64-bit seed from the session UUID so each card's
  /// fracture pattern is pinned for its lifetime.
  private var crackSeed: UInt64 {
    var uuid = session.id.uuid
    return withUnsafeBytes(of: &uuid) { $0.load(as: UInt64.self) }
  }

  private var cardBorderColor: Color {
    session.isPriority ? priorityColor.opacity(isHovered ? 0.92 : 0.76) : status.color.opacity(0.25)
  }

  /// Glow tint when the worktree PR's CI just finished. Green for an
  /// all-green run, red when at least one check failed. `.clear` (no
  /// glow) while CI is still running or when there's no PR.
  private var checksGlowColor: Color {
    switch BoardPullRequestChecks.outcome(pullRequest) {
    case .completed(let allPassed): allPassed ? .green : .red
    case .pending, .unknown: .clear
    }
  }

  private var cardBorderWidth: CGFloat {
    session.isPriority ? 2 : 1
  }

  private var cardBackground: some ShapeStyle {
    AnyShapeStyle(.background.secondary)
  }

  private var priorityColor: Color { .orange }

  private static let relativeDateFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter
  }()

  private var relativeTimestamp: String {
    Self.relativeDateFormatter.localizedString(for: session.lastActivityAt, relativeTo: Date())
  }
}

/// Leaf view that subscribes to `SessionFootprintStore` so 20-second RSS
/// samples only invalidate this tiny capsule rather than the whole card.
private struct SessionCardFootprintBadge: View {
  let sessionID: AgentSession.ID
  @Environment(\.sessionFootprintStore) private var footprintStore

  var body: some View {
    if let footprint = footprintStore?.footprint(for: sessionID) {
      let tint = Self.footprintTint(for: footprint.aggregatedBytes)
      let formatted = FootprintChip.formatBytes(footprint.aggregatedBytes)
      HStack(spacing: 4) {
        Image(systemName: "memorychip")
          .font(.caption2)
          .accessibilityHidden(true)
        Text(formatted)
          .font(.caption2.monospacedDigit())
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
      }
      .foregroundStyle(tint)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(tint.opacity(0.12))
      .clipShape(Capsule())
      .fixedSize(horizontal: true, vertical: false)
      .accessibilityLabel("Memory footprint: \(formatted)")
      .help(Self.footprintHelp(footprint, formattedTotal: formatted))
    }
  }

  private static func footprintHelp(
    _ footprint: ProcessFootprintSnapshot.SessionFootprint,
    formattedTotal: String
  ) -> String {
    let procs =
      "\(footprint.processCount) process"
      + (footprint.processCount == 1 ? "" : "es")
    let base =
      "\(procs) rooted at PID \(footprint.anchorPID) — \(formattedTotal)"
    if let heavy = footprint.heaviestLeaf, heavy.pid != footprint.anchorPID {
      return base + "\nHeaviest: \(FootprintChip.formatBytes(heavy.rssBytes)) \(heavy.command)"
    }
    return base
  }

  private static func footprintTint(for bytes: UInt64) -> Color {
    if bytes >= 6 * 1024 * 1024 * 1024 { return .red }
    if bytes >= 2 * 1024 * 1024 * 1024 { return .orange }
    return .secondary
  }
}

/// Put a reference's web URL on the clipboard. Shared by the chip and the
/// PR-stack popover row so both context menus copy the same thing.
private func copyReferenceLink(_ reference: SessionReference, linearOrgSlug: String) {
  guard let url = reference.url(linearOrgSlug: linearOrgSlug) else { return }
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(url.absoluteString, forType: .string)
}

/// A single reference chip: ticket id or PR number. Click opens the reference externally.
struct ReferenceChip: View {
  let reference: SessionReference
  let linearOrgSlug: String
  var onTap: (() -> Void)?
  /// Unlink a wrongly-associated reference. Nil hides the affordance.
  var onRemove: (() -> Void)?
  /// Manually attach another work item. Nil hides the affordance.
  var onAddLink: (() -> Void)?
  /// Latest checks/Greptile snapshot for a PR reference. Nil (and ignored
  /// for tickets) hides the CI glyph and score badge.
  var prSnapshot: PullRequestSnapshot?
  /// PR ownership for this chip's session. Default context = no ownership UI.
  var pullRequestOwnership = PullRequestOwnershipChipContext()

  /// When set (ticket chips only), hovering the chip reveals a preview
  /// popover with the ticket's title + markdown description. Click still
  /// deep-links to Linear, so the preview is purely additive.
  var ticketPreview: LinearTicket?

  /// The session's other tickets, listed in the hover preview under the
  /// primary ticket (full-screen header only). Non-empty also enables the
  /// preview when the primary ticket isn't in the inbox cache.
  var relatedTickets: [SessionReference] = []
  /// Inbox records used to put a title beside each related ticket id.
  var relatedTicketPreviewSource: [LinearTicket] = []
  /// Unlink a wrongly-associated related ticket. Nil hides the affordance.
  var onRemoveRelatedTicket: ((SessionReference) -> Void)?

  private var hasHoverPreview: Bool {
    ticketPreview != nil || !relatedTickets.isEmpty
  }

  /// Hover state machine. The preview shows while the pointer is over the
  /// chip *or* the popover, with a short reveal delay and an even shorter
  /// hide grace period so sliding the pointer from chip into the popover
  /// (to scroll/select) doesn't flicker it shut.
  @State private var isChipHovered = false
  @State private var isPreviewHovered = false
  @State private var isPreviewShown = false
  @State private var hoverTask: Task<Void, Never>?

  var body: some View {
    Button {
      onTap?()
      if let url = reference.url(linearOrgSlug: linearOrgSlug) {
        WebBrowser.open(url)
      }
    } label: {
      HStack(spacing: 3) {
        PullRequestOwnershipGlyph(
          role: pullRequestOwnership.role(for: reference),
          onOpenSession: pullRequestOwnership.onOpenSession
        )
        if case .pullRequest(_, _, _, let state, _) = reference, let state {
          Image(systemName: state.systemImage)
            .font(.caption2)
            .foregroundStyle(prStateColor(state))
            .accessibilityLabel("Pull request \(state.rawValue)")
        }
        if reference.isArtifactReference {
          Image(systemName: "sparkles")
            .font(.caption2)
            .foregroundStyle(.teal)
            .accessibilityHidden(true)
        }
        Text(reference.chipLabel)
          .font(.caption2.weight(.medium))
          .lineLimit(1)
        if case .pullRequest(_, _, _, let state, _) = reference, let prSnapshot,
          state?.showsLiveStatus ?? true {
          PRChecksGlyph(snapshot: prSnapshot)
          PRConflictGlyph(snapshot: prSnapshot)
          GreptileScoreBadge(score: prSnapshot.greptileScore)
        }
      }
      .foregroundStyle(.primary.opacity(isWatchedQuietly ? 0.55 : 0.85))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(chipBackground)
      .clipShape(Capsule())
    }
    .buttonStyle(.plain)
    .help(tooltip)
    .onHover { hovering in
      guard hasHoverPreview else { return }
      isChipHovered = hovering
      schedulePreviewUpdate()
    }
    .popover(isPresented: $isPreviewShown, arrowEdge: .bottom) {
      if hasHoverPreview {
        VStack(alignment: .leading, spacing: 0) {
          if let ticketPreview {
            TicketPreviewCard(ticket: ticketPreview, linearOrgSlug: linearOrgSlug)
          }
          if !relatedTickets.isEmpty {
            if ticketPreview != nil {
              Divider()
            }
            RelatedTicketsSection(
              tickets: relatedTickets,
              previewSource: relatedTicketPreviewSource,
              linearOrgSlug: linearOrgSlug,
              onRemove: onRemoveRelatedTicket
            )
          }
        }
        .onHover { hovering in
          isPreviewHovered = hovering
          schedulePreviewUpdate()
        }
      }
    }
    .contextMenu {
      if reference.url(linearOrgSlug: linearOrgSlug) != nil {
        Button {
          copyReferenceLink(reference, linearOrgSlug: linearOrgSlug)
        } label: {
          Label("Copy link", systemImage: "doc.on.doc")
        }
      }
      if let onAddLink {
        Button(action: onAddLink) {
          Label("Add link…", systemImage: "link.badge.plus")
        }
      }
      if let onRemove {
        Button(role: .destructive, action: onRemove) {
          Label("Remove link", systemImage: "link.badge.minus")
        }
      }
      PullRequestOwnershipMenuItems(reference: reference, context: pullRequestOwnership)
    }
  }

  /// A PR another session owns that the user already accepted (or that is
  /// settled) reads as background: muted label, no warning.
  private var isWatchedQuietly: Bool {
    guard let role = pullRequestOwnership.role(for: reference) else { return false }
    return role.isWatcher && !role.needsAttention
  }

  /// Re-evaluate whether the preview should be visible after a hover change.
  /// Reveal is delayed so quick fly-overs don't pop it; hide is delayed a
  /// little so the chip→popover hand-off survives the brief moment when
  /// neither reports hover.
  private func schedulePreviewUpdate() {
    hoverTask?.cancel()
    let shouldShow = isChipHovered || isPreviewHovered
    hoverTask = Task { @MainActor in
      let delay: Duration = shouldShow ? (isPreviewShown ? .zero : .milliseconds(450)) : .milliseconds(180)
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      isPreviewShown = shouldShow
    }
  }

  private var chipBackground: some ShapeStyle {
    switch reference {
    case .ticket:
      return AnyShapeStyle(Color.blue.opacity(0.15))
    case .pullRequest(_, _, _, let state, _):
      guard let state else { return AnyShapeStyle(Color.secondary.opacity(0.12)) }
      return AnyShapeStyle(prStateColor(state).opacity(0.15))
    case .artifact:
      return AnyShapeStyle(Color.teal.opacity(0.15))
    }
  }

  private func prStateColor(_ state: PRState) -> Color {
    switch state {
    case .open: return .green
    case .merged: return .purple
    case .closed: return .red
    case .draft: return .gray
    }
  }

  private var tooltip: String {
    switch reference {
    case .ticket(let id):
      let open = linearOrgSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "Open \(id) in the Linear desktop app"
        : "Open \(id) in Linear"
      guard !relatedTickets.isEmpty else { return open }
      let noun = relatedTickets.count == 1 ? "ticket" : "tickets"
      return "\(open) · hover for \(relatedTickets.count) related \(noun)"
    case .pullRequest(let owner, let repo, let number, let state, let title):
      let stateLabel = state?.rawValue ?? "loading…"
      let statusSuffix = prSnapshot?.statusHelpSuffix ?? ""
      let titleSuffix = (title?.isEmpty ?? true) ? "" : " — \(title ?? "")"
      let open = "Open \(owner)/\(repo) #\(number) (\(stateLabel)\(statusSuffix))\(titleSuffix) on GitHub"
      guard let role = pullRequestOwnership.role(for: reference) else { return open }
      return "\(open)\n\(role.helpText)"
    case .artifact(let id, _):
      return "Open Claude artifact \(id) in the browser"
    }
  }
}

/// Hover preview shown beside a ticket chip: the ticket's title plus its
/// markdown description, pulled from the cached `@Shared(.linearInbox)`
/// record. Reuses `MarkdownText` so it renders the same way as the inbox's
/// expanded row instead of dumping raw `**`/`[…](…)` markup.
private struct TicketPreviewCard: View {
  let ticket: LinearTicket
  let linearOrgSlug: String

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "tag.fill")
          .font(.caption)
          .foregroundStyle(.blue)
          .accessibilityHidden(true)
        Text(ticket.identifier)
          .font(.caption.monospaced().weight(.semibold))
        if let state = ticket.stateName {
          Text(state)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
        }
        Spacer(minLength: 12)
      }

      if let title = ticket.title, !title.isEmpty {
        Text(title)
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
      }

      Divider()

      Group {
        if let summary = ticket.summary, !summary.isEmpty {
          ScrollView {
            MarkdownText(source: summary)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 280)
        } else {
          Text(ticket.fetchedAt == nil ? "Loading description…" : "No description.")
        }
      }
      .font(.callout)
      .foregroundStyle(.secondary)
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)

      Label(
        linearOrgSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? "Click the chip to open in the Linear app"
          : "Click the chip to open in Linear",
        systemImage: "arrow.up.right.square"
      )
      .font(.caption2)
      .foregroundStyle(.tertiary)
    }
    .padding(14)
    .frame(width: 360)
  }
}

/// "Related tickets" block under the primary ticket's hover preview. Collapsed
/// by default: ticket detection can attach dozens of incidental ids, and a
/// wall of them would bury the ticket the session is actually about.
private struct RelatedTicketsSection: View {
  let tickets: [SessionReference]
  let previewSource: [LinearTicket]
  let linearOrgSlug: String
  var onRemove: ((SessionReference) -> Void)?

  @State private var isExpanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        isExpanded.toggle()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "tag")
            .font(.caption)
            .foregroundStyle(.blue)
            .accessibilityHidden(true)
          Text("Related tickets")
            .font(.caption.weight(.semibold))
          Text(verbatim: "\(tickets.count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
          Spacer(minLength: 12)
          Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(isExpanded ? "Hide related tickets" : "Show related tickets")

      if isExpanded {
        ScrollView {
          VStack(alignment: .leading, spacing: 2) {
            ForEach(tickets, id: \.dedupeKey) { ticket in
              row(ticket)
            }
          }
        }
        .frame(maxHeight: 240)
      }
    }
    .padding(14)
    .frame(width: 360, alignment: .leading)
  }

  private func row(_ reference: SessionReference) -> some View {
    Button {
      if let url = reference.url(linearOrgSlug: linearOrgSlug) {
        WebBrowser.open(url)
      }
    } label: {
      HStack(spacing: 8) {
        Text(reference.chipLabel)
          .font(.caption.monospaced().weight(.medium))
          .lineLimit(1)
        if let title = title(for: reference) {
          Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        Image(systemName: "arrow.up.forward")
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .contentShape(Rectangle())
      .padding(.vertical, 3)
    }
    .buttonStyle(.plain)
    .help("Open \(reference.chipLabel) in Linear")
    .contextMenu {
      if let onRemove {
        Button(role: .destructive) {
          onRemove(reference)
        } label: {
          Label("Remove link", systemImage: "link.badge.minus")
        }
      }
    }
  }

  private func title(for reference: SessionReference) -> String? {
    guard case .ticket(let id) = reference else { return nil }
    let match = previewSource.first { $0.identifier.caseInsensitiveCompare(id) == .orderedSame }
    guard let title = match?.title, !title.isEmpty else { return nil }
    return title
  }
}

/// Compact reference summary used on board cards and the terminal header.
/// Linear tickets stay visible; multiple PRs collapse into one stacked chip
/// with a dropdown list so PR-heavy sessions do not flood the layout.
struct SessionReferenceSummaryChips: View {
  let references: [SessionReference]
  var onPullRequestsPopoverOpened: (() -> Void)?
  /// Manual PR refresh from the popover header. Nil hides the button.
  var onRefreshPullRequests: (() -> Void)?
  var isRefreshingPullRequests = false
  /// Unlink a wrongly-associated reference. Nil hides the affordance.
  var onRemoveReference: ((SessionReference) -> Void)?
  /// Manually attach a work item. Surfaced as "Add link…" in each chip's
  /// context menu, beside "Remove link", so the add affordance sits where
  /// the user already right-clicks. Nil hides it.
  var onAddLink: (() -> Void)?
  /// Latest checks/Greptile snapshot per PR reference (dedupeKey). Empty
  /// hides the CI/score indicators on chips and popover rows.
  var prReferenceSnapshots: [String: PullRequestSnapshot] = [:]
  /// `dedupeKey` of the PR whose ball is in the user's court. On a multi-PR
  /// session the collapsed stack chip features this PR, so its inline CI/score
  /// indicators describe the same PR the reason pill names.
  var actionablePullRequestKey: String?
  /// PR ownership for this session's chips. Default context = no ownership UI.
  var pullRequestOwnership = PullRequestOwnershipChipContext()

  /// Cached Linear inbox records used to hover-preview the primary ticket
  /// chip's title + description. Empty (the default) disables the preview —
  /// only the full-screen header passes its `@Shared(.linearInbox)` through.
  var ticketPreviewSource: [LinearTicket] = []

  /// Which half of the summary to render. The full-screen header splits the
  /// two so the session title can sit between the ticket and its PRs.
  var parts: Parts = .all

  /// Fold the other tickets into the primary ticket chip's hover preview
  /// instead of a separate "+N" stack chip. The header opts in; cards keep
  /// the stack chip because they have no hover preview.
  var foldsRelatedTicketsIntoPreview = false

  enum Parts {
    case all
    case tickets
    case pullRequests

    var showsTickets: Bool { self != .pullRequests }
    var showsPullRequests: Bool { self != .tickets }
    /// Artifacts are work output, like PRs, so they travel with that half.
    var showsArtifacts: Bool { self != .tickets }
  }

  @AppStorage("supacool.references.linearOrg") private var linearOrgSlug: String = ""

  private var tickets: [SessionReference] {
    references.filter {
      if case .ticket = $0 { return true }
      return false
    }
  }

  private var pullRequests: [SessionReference] {
    references.filter(\.isPullRequestReference)
  }

  private var artifacts: [SessionReference] {
    references.filter(\.isArtifactReference)
  }

  /// Matching cached inbox record for a ticket reference, if any. Returns
  /// nil when no preview source was supplied or the ticket isn't in the
  /// inbox — the chip then behaves as a plain deep-link.
  private func ticketPreview(for reference: SessionReference) -> LinearTicket? {
    guard case .ticket(let id) = reference, !ticketPreviewSource.isEmpty else { return nil }
    return ticketPreviewSource.first { $0.identifier.caseInsensitiveCompare(id) == .orderedSame }
  }

  var body: some View {
    // A row at its natural width can be wider than a board card (ticket +
    // "N artifacts" + PR stack). The card pins its width with
    // `.frame(width:)`, which centres an overflowing child, so the whole
    // card used to spill out on both sides and break the grid columns.
    // Try the full row, then a shorter artifact label, and as a last resort
    // let the chip labels truncate inside the width on offer.
    ViewThatFits(in: .horizontal) {
      chipRow(compactArtifacts: false)
        .fixedSize(horizontal: true, vertical: false)
      chipRow(compactArtifacts: true)
        .fixedSize(horizontal: true, vertical: false)
      chipRow(compactArtifacts: true)
    }
  }

  private func chipRow(compactArtifacts: Bool) -> some View {
    HStack(spacing: 4) {
      if parts.showsTickets {
        ticketChips
      }
      if parts.showsArtifacts {
        artifactChips(compact: compactArtifacts)
      }
      if parts.showsPullRequests {
        pullRequestChips
      }
    }
    .lineLimit(1)
  }

  @ViewBuilder
  private var ticketChips: some View {
    if let ticket = tickets.first {
      ReferenceChip(
        reference: ticket,
        linearOrgSlug: linearOrgSlug,
        onRemove: onRemoveReference.map { remove in { remove(ticket) } },
        onAddLink: onAddLink,
        ticketPreview: ticketPreview(for: ticket),
        relatedTickets: foldsRelatedTicketsIntoPreview ? Array(tickets.dropFirst()) : [],
        relatedTicketPreviewSource: ticketPreviewSource,
        onRemoveRelatedTicket: onRemoveReference
      )
    }
    if tickets.count > 1, !foldsRelatedTicketsIntoPreview {
      ReferenceStackChip(
        kind: .tickets,
        references: Array(tickets.dropFirst()),
        linearOrgSlug: linearOrgSlug,
        onRemoveReference: onRemoveReference,
        onAddLink: onAddLink
      )
    }
  }

  @ViewBuilder
  private var pullRequestChips: some View {
    if pullRequests.count == 1, let pullRequest = pullRequests.first {
      ReferenceChip(
        reference: pullRequest,
        linearOrgSlug: linearOrgSlug,
        onTap: onPullRequestsPopoverOpened,
        onRemove: onRemoveReference.map { remove in { remove(pullRequest) } },
        onAddLink: onAddLink,
        prSnapshot: prReferenceSnapshots[pullRequest.dedupeKey],
        pullRequestOwnership: pullRequestOwnership
      )
    } else if pullRequests.count > 1 {
      ReferenceStackChip(
        kind: .pullRequests,
        references: pullRequests,
        linearOrgSlug: linearOrgSlug,
        onPopoverOpened: onPullRequestsPopoverOpened,
        onRefresh: onRefreshPullRequests,
        isRefreshing: isRefreshingPullRequests,
        onRemoveReference: onRemoveReference,
        onAddLink: onAddLink,
        prReferenceSnapshots: prReferenceSnapshots,
        actionablePullRequestKey: actionablePullRequestKey,
        pullRequestOwnership: pullRequestOwnership
      )
    }
  }

  @ViewBuilder
  private func artifactChips(compact: Bool) -> some View {
    if artifacts.count == 1, let artifact = artifacts.first {
      ReferenceChip(
        reference: artifact,
        linearOrgSlug: linearOrgSlug,
        onRemove: onRemoveReference.map { remove in { remove(artifact) } },
        onAddLink: onAddLink
      )
    } else if artifacts.count > 1 {
      ReferenceStackChip(
        kind: .artifacts,
        references: artifacts,
        linearOrgSlug: linearOrgSlug,
        onRemoveReference: onRemoveReference,
        onAddLink: onAddLink,
        isCompact: compact
      )
    }
  }
}

/// Presentation model for the reference stack popover.
///
/// Once merged or closed PR noise reaches the threshold, those settled PRs
/// collapse into their own expandable rows so active/open PRs stay
/// immediately visible. Merged and closed collapse independently.
nonisolated struct ReferenceStackPopoverPresentation: Equatable, Sendable {
  /// Collapse a settled-state PR group once it reaches this many entries.
  static let pullRequestCollapseThreshold = 3

  let primaryReferences: [SessionReference]
  let collapsedMergedPullRequests: [SessionReference]
  let collapsedClosedPullRequests: [SessionReference]

  init(
    references: [SessionReference],
    collapsePullRequests: Bool,
    threshold: Int = Self.pullRequestCollapseThreshold
  ) {
    guard collapsePullRequests else {
      primaryReferences = references
      collapsedMergedPullRequests = []
      collapsedClosedPullRequests = []
      return
    }

    let merged = references.filter { $0.isPullRequest(in: .merged) }
    let closed = references.filter { $0.isPullRequest(in: .closed) }
    let collapseMerged = merged.count >= threshold
    let collapseClosed = closed.count >= threshold

    collapsedMergedPullRequests = collapseMerged ? merged : []
    collapsedClosedPullRequests = collapseClosed ? closed : []
    primaryReferences = references.filter { reference in
      if collapseMerged, reference.isPullRequest(in: .merged) { return false }
      if collapseClosed, reference.isPullRequest(in: .closed) { return false }
      return true
    }
  }

  /// The PR surfaced in the collapsed stack chip's label.
  ///
  /// `preferring` is the PR whose ball is in the user's court — the one the
  /// card's reason pill is spelling out. It wins outright, because a chip that
  /// features a *different* PR paints that PR's CI glyph and Greptile score
  /// beside the pill, and the two then read as a contradiction: a green
  /// "✓ 5/5" chip sitting next to a red "2 checks failed".
  ///
  /// Without an actionable PR the old order stands: an open PR is the work in
  /// flight, so it wins over settled ones; drafts come next. With only settled
  /// PRs the newest mention beats the oldest — `references` keeps insertion
  /// order, so `first` would pin the chip to a long-merged PR forever.
  nonisolated static func featuredPullRequest(
    in references: [SessionReference],
    preferring dedupeKey: String? = nil
  ) -> SessionReference? {
    if let dedupeKey,
      let preferred = references.first(where: { $0.dedupeKey == dedupeKey }),
      case .pullRequest = preferred
    {
      return preferred
    }
    return references.first { $0.isPullRequest(in: .open) }
      ?? references.first { $0.isPullRequest(in: .draft) }
      ?? references.last
  }
}

private extension SessionReference {
  nonisolated func isPullRequest(in state: PRState) -> Bool {
    guard case .pullRequest(_, _, _, let prState, _) = self else { return false }
    return prState == state
  }
}

private struct ReferenceStackChip: View {
  enum Kind {
    case pullRequests
    case tickets
    case artifacts

    var title: String {
      switch self {
      case .pullRequests: return "Pull requests"
      case .tickets: return "Other tickets"
      case .artifacts: return "Claude artifacts"
      }
    }

    var systemImage: String {
      switch self {
      case .pullRequests: return "rectangle.stack.fill"
      case .tickets: return "tag.fill"
      case .artifacts: return "sparkles"
      }
    }
  }

  let kind: Kind
  let references: [SessionReference]
  let linearOrgSlug: String
  var onPopoverOpened: (() -> Void)?
  /// Manual refresh button in the popover header. Nil hides it.
  var onRefresh: (() -> Void)?
  /// Shows a spinner in place of the refresh button while a fetch runs —
  /// manual or automatic.
  var isRefreshing = false
  /// Unlink a wrongly-associated reference. Nil hides the affordance.
  var onRemoveReference: ((SessionReference) -> Void)?
  /// Manually attach another work item. Nil hides the affordance.
  var onAddLink: (() -> Void)?
  /// Latest checks/Greptile snapshot per PR reference (dedupeKey). Empty
  /// hides the CI/score indicators on the popover rows.
  var prReferenceSnapshots: [String: PullRequestSnapshot] = [:]
  /// `dedupeKey` of the PR whose ball is in the user's court, so the collapsed
  /// label features that PR instead of whichever one happens to be open first.
  /// Nil falls back to the open → draft → newest heuristic.
  var actionablePullRequestKey: String?
  /// PR ownership for the popover rows. Default context = no ownership UI.
  var pullRequestOwnership = PullRequestOwnershipChipContext()
  /// Drop the noun from the label ("3" instead of "3 artifacts") when the
  /// chip row is short on room. The glyph and tooltip still say what it is.
  var isCompact = false

  @State private var isPopoverShown: Bool = false
  @State private var isMergedPullRequestsExpanded: Bool = false
  @State private var isClosedPullRequestsExpanded: Bool = false

  var body: some View {
    Button {
      isPopoverShown.toggle()
      if isPopoverShown {
        onPopoverOpened?()
      }
    } label: {
      HStack(spacing: 4) {
        if pullRequestOwnership.needsAttention(references) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption2)
            .foregroundStyle(.yellow)
            .accessibilityLabel("A pull request here is owned by another session")
        }
        stackGlyph
        Text(chipText)
          .font(.caption2.weight(.medium))
          .lineLimit(1)
        // One mark per live PR rather than the featured PR's glyphs. A
        // collapsed stack is exactly where a single "✓ 5/5" lies: it grades
        // one PR while three more hide behind the "+3". The strip hides
        // itself when the stack holds no live PRs, so ticket stacks and
        // all-merged PR stacks stay clean.
        PRHealthBarStrip(bars: healthBars)
      }
      .foregroundStyle(.primary.opacity(0.85))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(tint.opacity(0.15))
      .clipShape(Capsule())
    }
    .buttonStyle(.plain)
    .help(helpText)
    .popover(isPresented: $isPopoverShown, arrowEdge: .bottom) {
      popoverContent
    }
  }

  private var stackGlyph: some View {
    ZStack {
      ForEach(0..<min(references.count, 3), id: \.self) { index in
        RoundedRectangle(cornerRadius: 2, style: .continuous)
          .strokeBorder(tint.opacity(0.75), lineWidth: 1)
          .background(
            RoundedRectangle(cornerRadius: 2, style: .continuous)
              .fill(tint.opacity(0.08))
          )
          .frame(width: 10, height: 8)
          .offset(x: CGFloat(index) * 2, y: CGFloat(index) * -1)
      }
    }
    .frame(width: 16, height: 11)
  }

  /// The PR whose number + status the collapsed label represents. Nil for
  /// ticket stacks, where no per-item CI/score vocabulary applies.
  private var featuredPullRequest: SessionReference? {
    guard kind == .pullRequests else { return nil }
    return ReferenceStackPopoverPresentation.featuredPullRequest(
      in: references,
      preferring: actionablePullRequestKey
    )
  }

  /// Health marks for this stack's live PRs. Empty for ticket stacks, which
  /// have no CI/score vocabulary.
  private var healthBars: [PRHealthBar] {
    guard kind == .pullRequests else { return [] }
    return prReferenceSnapshots.healthBars(of: references)
  }

  private var chipText: String {
    switch kind {
    case .pullRequests:
      guard case .pullRequest(_, _, let number, _, _) = featuredPullRequest else {
        return "\(references.count) PRs"
      }
      return "#\(number) +\(references.count - 1)"
    case .tickets:
      return "+\(references.count)"
    case .artifacts:
      return isCompact ? "\(references.count)" : "\(references.count) artifacts"
    }
  }

  private var helpText: String {
    switch kind {
    case .pullRequests:
      // One line per live PR, matching the strip's marks left to right, so
      // the tooltip explains every colour rather than only the featured PR's.
      let lines = healthBars.map(\.summary)
      let ownershipLines = references.compactMap { reference -> String? in
        guard let role = pullRequestOwnership.role(for: reference), role.needsAttention,
          case .pullRequest(_, _, let number, _, _) = reference
        else { return nil }
        return "#\(number): \(role.helpText)"
      }
      return (["Show \(references.count) pull requests"] + lines + ownershipLines).joined(separator: "\n")
    case .tickets:
      let noun = references.count == 1 ? "ticket" : "tickets"
      return "Show \(references.count) more \(noun)"
    case .artifacts:
      return "Show \(references.count) Claude artifacts"
    }
  }

  private var tint: Color {
    switch kind {
    case .tickets:
      return .blue
    case .artifacts:
      return .teal
    case .pullRequests:
      // Tint follows the PR the label names. Ranking states across the whole
      // stack let a stale closed PR paint the chip red next to a live draft.
      guard case .pullRequest(_, _, _, let state?, _) = featuredPullRequest else {
        return .secondary
      }
      return prStateColor(state)
    }
  }

  private var popoverPresentation: ReferenceStackPopoverPresentation {
    ReferenceStackPopoverPresentation(
      references: references,
      collapsePullRequests: kind == .pullRequests
    )
  }

  private var popoverContent: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(kind.title, systemImage: kind.systemImage)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer(minLength: 12)
        refreshControl
      }
      VStack(alignment: .leading, spacing: 4) {
        ForEach(popoverPresentation.primaryReferences, id: \.dedupeKey) { reference in
          referenceRow(reference)
        }
        if !popoverPresentation.collapsedMergedPullRequests.isEmpty {
          collapsedPullRequestsSection(
            state: .merged,
            references: popoverPresentation.collapsedMergedPullRequests,
            isExpanded: $isMergedPullRequestsExpanded
          )
        }
        if !popoverPresentation.collapsedClosedPullRequests.isEmpty {
          collapsedPullRequestsSection(
            state: .closed,
            references: popoverPresentation.collapsedClosedPullRequests,
            isExpanded: $isClosedPullRequestsExpanded
          )
        }
      }
    }
    .padding(12)
    .frame(minWidth: 220, maxWidth: 420, alignment: .leading)
  }

  @ViewBuilder
  private var refreshControl: some View {
    if isRefreshing {
      ProgressView()
        .controlSize(.mini)
        .help("Refreshing pull request status…")
    } else if let onRefresh {
      Button(action: onRefresh) {
        Image(systemName: "arrow.clockwise")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("Refresh pull request status now")
      .accessibilityLabel("Refresh pull requests")
    }
  }

  @ViewBuilder
  private func collapsedPullRequestsSection(
    state: PRState,
    references: [SessionReference],
    isExpanded: Binding<Bool>
  ) -> some View {
    settledPullRequestsDisclosureRow(state: state, count: references.count, isExpanded: isExpanded)
    if isExpanded.wrappedValue {
      ForEach(references, id: \.dedupeKey) { reference in
        referenceRow(reference)
          .padding(.leading, 18)
      }
    }
  }

  private func settledPullRequestsDisclosureRow(
    state: PRState,
    count: Int,
    isExpanded: Binding<Bool>
  ) -> some View {
    let label = state == .merged ? "merged" : "closed"
    return Button {
      isExpanded.wrappedValue.toggle()
    } label: {
      HStack(spacing: 8) {
        Image(systemName: state.systemImage)
          .font(.caption)
          .foregroundStyle(prStateColor(state))
          .frame(width: 14)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text("\(count) \(label) pull requests")
            .font(.caption.weight(.medium))
            .lineLimit(1)
          Text(isExpanded.wrappedValue ? "Hide \(label) PRs" : "Show \(label) PRs")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 12)
        Image(systemName: "chevron.right")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.tertiary)
          .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
          .accessibilityHidden(true)
      }
      .contentShape(Rectangle())
      .padding(.vertical, 4)
    }
    .buttonStyle(.plain)
    .help("\(isExpanded.wrappedValue ? "Hide" : "Show") \(count) \(label) pull requests")
  }

  private func referenceRow(_ reference: SessionReference) -> some View {
    Button {
      open(reference)
    } label: {
      HStack(spacing: 8) {
        PullRequestOwnershipGlyph(
          role: pullRequestOwnership.role(for: reference),
          onOpenSession: pullRequestOwnership.onOpenSession,
          afterOpen: { isPopoverShown = false }
        )
        Image(systemName: rowSystemImage(for: reference))
          .font(.caption)
          .foregroundStyle(rowTint(for: reference))
          .frame(width: 14)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(rowTitle(for: reference))
            .font(.caption.weight(.medium))
            .lineLimit(1)
          Text(rowSubtitle(for: reference))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            // Middle truncation keeps both the repo's tail and the PR state
            // visible when owner/repo is long.
            .truncationMode(.middle)
        }
        Spacer(minLength: 12)
        // CI checks and the Greptile score only matter while a PR is still in
        // play; once merged or closed they're settled history and just add
        // noise. `PRState.showsLiveStatus` owns that rule.
        if case let .pullRequest(_, _, _, state, _) = reference,
          state?.showsLiveStatus ?? true,
          let snapshot = prReferenceSnapshots[reference.dedupeKey]
        {
          PRChecksSummaryText(checks: snapshot.statusChecks)
          PRConflictGlyph(snapshot: snapshot)
          GreptileScoreBadge(score: snapshot.greptileScore)
        }
        Image(systemName: "arrow.up.forward")
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .contentShape(Rectangle())
      .padding(.vertical, 4)
    }
    .buttonStyle(.plain)
    .help(rowHelp(for: reference))
    .contextMenu {
      if reference.url(linearOrgSlug: linearOrgSlug) != nil {
        Button {
          copyReferenceLink(reference, linearOrgSlug: linearOrgSlug)
          isPopoverShown = false
        } label: {
          Label("Copy link", systemImage: "doc.on.doc")
        }
      }
      if let onAddLink {
        Button {
          onAddLink()
          isPopoverShown = false
        } label: {
          Label("Add link…", systemImage: "link.badge.plus")
        }
      }
      if let onRemoveReference {
        Button(role: .destructive) {
          onRemoveReference(reference)
          isPopoverShown = false
        } label: {
          Label("Remove link", systemImage: "link.badge.minus")
        }
      }
      PullRequestOwnershipMenuItems(reference: reference, context: pullRequestOwnership) {
        isPopoverShown = false
      }
    }
  }

  private func open(_ reference: SessionReference) {
    guard let url = reference.url(linearOrgSlug: linearOrgSlug) else { return }
    WebBrowser.open(url)
    isPopoverShown = false
  }

  private func rowSystemImage(for reference: SessionReference) -> String {
    switch reference {
    case .ticket:
      return "tag.fill"
    case .pullRequest:
      return "number.circle"
    case .artifact:
      return "sparkles"
    }
  }

  private func rowTint(for reference: SessionReference) -> Color {
    switch reference {
    case .ticket:
      return .blue
    case .pullRequest(_, _, _, let state, _):
      guard let state else { return .secondary }
      return prStateColor(state)
    case .artifact:
      return .teal
    }
  }

  /// Row headline: the id and the work-item title are what the user scans
  /// for, so they get the full line width. Repo coordinates move to the
  /// subtitle where truncation is harmless.
  private func rowTitle(for reference: SessionReference) -> String {
    switch reference {
    case .ticket(let id):
      return id
    case .pullRequest(_, _, let number, _, let title):
      guard let title, !title.isEmpty else { return "#\(number)" }
      return "#\(number) \(title)"
    case .artifact(let id, _):
      return id
    }
  }

  private func rowSubtitle(for reference: SessionReference) -> String {
    switch reference {
    case .ticket:
      return linearOrgSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "Linear desktop app"
        : "Linear issue"
    case .pullRequest(let owner, let repo, _, let state, _):
      return "\(owner)/\(repo) · \((state?.rawValue ?? "loading…").capitalized)"
    case .artifact(_, let isCode):
      return isCode ? "Claude Code artifact" : "Claude artifact"
    }
  }

  private func rowHelp(for reference: SessionReference) -> String {
    switch reference {
    case .ticket(let id):
      return linearOrgSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "Open \(id) in the Linear desktop app"
        : "Open \(id) in Linear"
    case .pullRequest(let owner, let repo, let number, let state, let title):
      let stateLabel = state?.rawValue ?? "loading…"
      let statusSuffix = prReferenceSnapshots[reference.dedupeKey]?.statusHelpSuffix ?? ""
      let titleSuffix = (title?.isEmpty ?? true) ? "" : " — \(title ?? "")"
      let open = "Open \(owner)/\(repo) #\(number) (\(stateLabel)\(statusSuffix))\(titleSuffix) on GitHub"
      guard let role = pullRequestOwnership.role(for: reference) else { return open }
      return "\(open)\n\(role.helpText)"
    case .artifact(let id, _):
      return "Open Claude artifact \(id) in the browser"
    }
  }

  private func prStateColor(_ state: PRState) -> Color {
    switch state {
    case .open: return .green
    case .merged: return .purple
    case .closed: return .red
    case .draft: return .gray
    }
  }
}

#Preview {
  let session = AgentSession(
    repositoryID: "/tmp/repo",
    worktreeID: "/tmp/repo",
    agent: .claude,
    initialPrompt: "Refactor the auth module to use async/await",
    displayName: "Refactor auth module",
    references: [
      .ticket(id: "CEN-1234"),
      .pullRequest(
        owner: "foo", repo: "bar", number: 42, state: .open,
        title: "Refactor the auth module to use async/await"
      ),
      .pullRequest(owner: "foo", repo: "bar", number: 43, state: .draft, title: nil),
    ]
  )
  return VStack {
    SessionCardView(
      session: session,
      repositoryName: "my-repo",
      status: .inProgress,
      onTap: {},
      onRemove: {},
      onTogglePriority: {},
      prReferenceSnapshots: [
        "pr:foo/bar#42": PullRequestSnapshot(
          state: .open,
          title: "Refactor the auth module to use async/await",
          statusChecks: [
            GithubPullRequestStatusCheck(name: "Unit Tests", status: "COMPLETED", conclusion: "FAILURE"),
            GithubPullRequestStatusCheck(name: "Lint", status: "COMPLETED", conclusion: "SUCCESS"),
          ],
          greptileScore: 4
        ),
      ]
    )
    SessionCardView(
      session: session,
      repositoryName: "my-repo",
      status: .waitingOnMe,
      // A fleet of ports: the scanner picks the web-like one for the link and
      // parks the rest in the chip's context menu.
      serverLifecycle: BoardFeature.ServerLifecycleViewState(
        workspacePath: "/tmp/repo",
        name: "Dev server",
        status: .running,
        detail: "Service Status",
        endpoints: [
          ServerEndpoint(port: 8688),
          ServerEndpoint(port: 8686),
          ServerEndpoint(port: 3606),
          ServerEndpoint(port: 5433),
        ]
      ),
      onTap: {},
      onRemove: {},
      onTogglePriority: {}
    )
    SessionCardView(
      session: session,
      repositoryName: "my-repo",
      status: .detached,
      // Stopped: the ports are remembered but must not be offered as links.
      serverLifecycle: BoardFeature.ServerLifecycleViewState(
        workspacePath: "/tmp/repo",
        name: "Dev server",
        status: .stopped,
        detail: nil,
        endpoints: [ServerEndpoint(port: 3606)]
      ),
      onTap: {},
      onRemove: {},
      onTogglePriority: {}
    )
  }
  .padding()
  .frame(width: 280)
}
