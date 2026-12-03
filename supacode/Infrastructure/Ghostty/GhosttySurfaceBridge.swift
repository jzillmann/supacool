import AppKit
import ComposableArchitecture
import Foundation
import GhosttyKit

@MainActor
final class GhosttySurfaceBridge {
  let state = GhosttySurfaceState()
  var surface: ghostty_surface_t?
  weak var surfaceView: GhosttySurfaceView?
  var onTitleChange: ((String) -> Void)?
  var onSplitAction: ((GhosttySplitAction) -> Bool)?
  var onCloseRequest: ((Bool) -> Void)?
  var onNewTab: (() -> Bool)?
  var onCloseTab: ((ghostty_action_close_tab_mode_e) -> Bool)?
  var onGotoTab: ((ghostty_action_goto_tab_e) -> Bool)?
  var onMoveTab: ((ghostty_action_move_tab_s) -> Bool)?
  var onCommandPaletteToggle: (() -> Bool)?
  var onProgressReport: ((ghostty_action_progress_report_state_e) -> Void)?
  // Used by blocking script completion detection in WorktreeTerminalState.
  // Both callbacks are set on every surface but guarded by the
  // blockingScripts dict in the handlers.
  var onCommandFinished: ((Int?) -> Void)?
  var onChildExited: ((UInt32) -> Void)?
  var onDesktopNotification: ((String, String) -> Void)?
  /// Invoked for every byte group the user (or programmatic caller) sends
  /// toward the PTY — physical keystrokes via GhosttySurfaceView, paste via
  /// `insertText`, programmatic `sendText` / `sendCommand`. The raw, decoded
  /// UTF-8 string is passed through. The caller (TranscriptRecorder wiring
  /// in WorktreeTerminalState) is responsible for honoring `state.secureInput`
  /// — this bridge stays agnostic so the same hook can be used for other
  /// consumers (e.g. screen-reader feedback) if they want different gating.
  var onInputTap: ((String) -> Void)?
  /// Dropped text whose paste is in flight. A drop goes through ghostty's paste
  /// protection, so it must reach `onInputTap` only once the paste actually
  /// happens: never for a cancelled unsafe drop.
  private var pendingDropPaste: String?
  /// Paste-confirmation requests (ghostty's opaque request state, as bits) waiting
  /// on the user. Ghostty frees a request only when it is completed or denied, so
  /// `GhosttySurfaceView.closeSurface` denies whatever is still here before it frees
  /// the surface; the alert's late answer then finds nothing to complete.
  private var pendingPasteRequests: Set<UInt> = []
  /// Invoked when the user submits a command via a control-only keypress
  /// (Return/Enter). Kept separate from `onInputTap` so transcript logging
  /// can continue to ignore low-signal control keys while status tracking
  /// still sees prompt submissions.
  var onInputSubmitted: (() -> Void)?
  /// Supacool: "Pin Selection" in the surface's right-click menu, with the
  /// selected text. Nil hides the menu item (surfaces outside a session).
  var onPinSelection: ((String) -> Void)?
  private var progressResetTask: Task<Void, Never>?

  deinit {
    progressResetTask?.cancel()
  }

  func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
    if let handled = handleAppAction(action) { return handled }
    if let handled = handleSplitAction(action) { return handled }
    if handleTitleAndPath(action) { return false }
    if handleCommandStatus(action) { return false }
    if let handled = handleOpenURL(action) { return handled }
    if handleMouseAndLink(action) { return false }
    if handleSearchAndScroll(action) { return false }
    if handleSizeAndKey(action) { return false }
    if handleConfigAndShell(action) { return false }
    return false
  }

  func sendText(_ text: String) {
    guard let surface else { return }
    onInputTap?(text)
    text.withCString { ptr in
      ghostty_surface_text(surface, ptr, UInt(text.lengthOfBytes(using: .utf8)))
    }
  }

  /// Returns the PID of the foreground process group currently driving
  /// this surface — typically the shell if no command is running, or
  /// the launched command (agent CLI, script, etc.) while it executes.
  /// Returns `nil` when the surface has no running child or when the
  /// PID comes back as zero (unspawned / exited).
  ///
  /// Exposed so Supacool can attribute memory/CPU usage of the process
  /// tree rooted at this PID back to the specific session card in the
  /// board UI.
  var foregroundPID: Int32? {
    guard let surface else { return nil }
    let raw = ghostty_surface_foreground_pid(surface)
    guard raw > 0, raw <= UInt64(Int32.max) else { return nil }
    return Int32(raw)
  }

  func sendCommand(_ command: String) {
    let finalCommand = command.hasSuffix("\n") ? command : "\(command)\n"
    sendText(finalCommand)
  }

  /// Synthesizes a Return key press + release. `sendText` goes through
  /// ghostty's paste path, so under bracketed paste (which agent TUIs like
  /// Claude Code enable) a trailing "\n" arrives *inside* the paste markers
  /// and is inserted as literal text instead of submitting. A programmatic
  /// submit must therefore be a real key event, exactly like the user
  /// pressing Enter after a paste.
  func sendEnterKey() {
    guard let surface else { return }
    onInputSubmitted?()
    var key = ghostty_input_key_s()
    key.action = GHOSTTY_ACTION_PRESS
    key.keycode = 36  // kVK_Return
    key.composing = false
    key.mods = GHOSTTY_MODS_NONE
    key.consumed_mods = GHOSTTY_MODS_NONE
    key.unshifted_codepoint = 0x0D
    "\r".withCString { ptr in
      key.text = ptr
      _ = ghostty_surface_key(surface, key)
    }
    key.action = GHOSTTY_ACTION_RELEASE
    key.text = nil
    _ = ghostty_surface_key(surface, key)
  }

  /// What slice of the surface a `readScreenContents` call should read.
  /// The names map onto ghostty's `point.Tag` (see
  /// `ThirdParty/ghostty/src/terminal/point.zig`), whose C enum reads
  /// `ACTIVE, VIEWPORT, SCREEN, SURFACE(=history)` in that order.
  ///   - `.active`: the bottom `rows` lines the running program can address —
  ///      the last screenful, regardless of where the user scrolled. Cheap
  ///      and bounded; the only scope a 1 s poll may use.
  ///   - `.surface`: everything the surface holds — scrollback history PLUS
  ///      the written rows (ghostty's `screen` tag). Multi-megabyte on a
  ///      long-lived agent tab; for the transcript recorder and on-demand
  ///      reads only. Deliberately NOT `GHOSTTY_POINT_SURFACE`, which is
  ///      ghostty's `history` tag and stops just short of the active area —
  ///      a "full" read through it drops the agent's last screenful.
  enum ScreenReadScope {
    case active
    case surface
  }

  /// Reads the terminal contents as plain text using the GhosttyKit C API.
  /// Returns an empty string when the surface is unavailable or the read fails.
  func readScreenContents(scope: ScreenReadScope = .active) -> String {
    guard let surface else { return "" }
    var text = ghostty_text_s()
    let tag: ghostty_point_tag_e =
      switch scope {
      case .active: GHOSTTY_POINT_ACTIVE
      case .surface: GHOSTTY_POINT_SCREEN
      }
    let selection = ghostty_selection_s(
      top_left: ghostty_point_s(
        tag: tag,
        coord: GHOSTTY_POINT_COORD_TOP_LEFT,
        x: 0,
        y: 0
      ),
      bottom_right: ghostty_point_s(
        tag: tag,
        coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
        x: 0,
        y: 0
      ),
      rectangle: false
    )
    guard ghostty_surface_read_text(surface, selection, &text) else { return "" }
    defer { ghostty_surface_free_text(surface, &text) }
    return String(cString: text.text)
  }

  func closeSurface(processAlive: Bool) {
    onCloseRequest?(processAlive)
  }

  private func handleAppAction(_ action: ghostty_action_s) -> Bool? {
    switch action.tag {
    case GHOSTTY_ACTION_NEW_TAB:
      return onNewTab?() ?? false
    case GHOSTTY_ACTION_CLOSE_TAB:
      return onCloseTab?(action.action.close_tab_mode) ?? false
    case GHOSTTY_ACTION_GOTO_TAB:
      return onGotoTab?(action.action.goto_tab) ?? false
    case GHOSTTY_ACTION_MOVE_TAB:
      return onMoveTab?(action.action.move_tab) ?? false
    case GHOSTTY_ACTION_TOGGLE_COMMAND_PALETTE:
      return onCommandPaletteToggle?() ?? false
    case GHOSTTY_ACTION_GOTO_WINDOW,
      GHOSTTY_ACTION_TOGGLE_QUICK_TERMINAL,
      GHOSTTY_ACTION_CLOSE_ALL_WINDOWS:
      return false
    case GHOSTTY_ACTION_UNDO:
      NSApp.sendAction(#selector(UndoManager.undo), to: nil, from: nil)
      return true
    case GHOSTTY_ACTION_REDO:
      NSApp.sendAction(#selector(UndoManager.redo), to: nil, from: nil)
      return true
    default:
      return nil
    }
  }

  private func handleSplitAction(_ action: ghostty_action_s) -> Bool? {
    switch action.tag {
    case GHOSTTY_ACTION_NEW_SPLIT:
      let direction = splitDirection(from: action.action.new_split)
      guard let direction else { return false }
      return onSplitAction?(.newSplit(direction: direction)) ?? false

    case GHOSTTY_ACTION_GOTO_SPLIT:
      let direction = focusDirection(from: action.action.goto_split)
      guard let direction else { return false }
      return onSplitAction?(.gotoSplit(direction: direction)) ?? false

    case GHOSTTY_ACTION_RESIZE_SPLIT:
      let resize = action.action.resize_split
      let direction = resizeDirection(from: resize.direction)
      guard let direction else { return false }
      return onSplitAction?(.resizeSplit(direction: direction, amount: resize.amount)) ?? false

    case GHOSTTY_ACTION_EQUALIZE_SPLITS:
      return onSplitAction?(.equalizeSplits) ?? false

    case GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM:
      return onSplitAction?(.toggleSplitZoom) ?? false

    default:
      return nil
    }
  }

  private func splitDirection(from value: ghostty_action_split_direction_e) -> GhosttySplitAction
    .NewDirection?
  {
    switch value {
    case GHOSTTY_SPLIT_DIRECTION_LEFT:
      return .left
    case GHOSTTY_SPLIT_DIRECTION_RIGHT:
      return .right
    case GHOSTTY_SPLIT_DIRECTION_UP:
      return .top
    case GHOSTTY_SPLIT_DIRECTION_DOWN:
      return .down
    default:
      return nil
    }
  }

  private func focusDirection(from value: ghostty_action_goto_split_e) -> GhosttySplitAction
    .FocusDirection?
  {
    switch value {
    case GHOSTTY_GOTO_SPLIT_PREVIOUS:
      return .previous
    case GHOSTTY_GOTO_SPLIT_NEXT:
      return .next
    case GHOSTTY_GOTO_SPLIT_LEFT:
      return .left
    case GHOSTTY_GOTO_SPLIT_RIGHT:
      return .right
    case GHOSTTY_GOTO_SPLIT_UP:
      return .top
    case GHOSTTY_GOTO_SPLIT_DOWN:
      return .down
    default:
      return nil
    }
  }

  private func resizeDirection(from value: ghostty_action_resize_split_direction_e)
    -> GhosttySplitAction.ResizeDirection?
  {
    switch value {
    case GHOSTTY_RESIZE_SPLIT_LEFT:
      return .left
    case GHOSTTY_RESIZE_SPLIT_RIGHT:
      return .right
    case GHOSTTY_RESIZE_SPLIT_UP:
      return .top
    case GHOSTTY_RESIZE_SPLIT_DOWN:
      return .down
    default:
      return nil
    }
  }

  private func handleTitleAndPath(_ action: ghostty_action_s) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_SET_TITLE:
      if let title = string(from: action.action.set_title.title) {
        if state.title != title {
          state.title = title
          onTitleChange?(title)
          if let surfaceView, surfaceView.window != nil {
            NSAccessibility.post(element: surfaceView, notification: .titleChanged)
          }
        }
      }
      return true

    case GHOSTTY_ACTION_PROMPT_TITLE:
      if state.promptTitle != action.action.prompt_title {
        state.promptTitle = action.action.prompt_title
      }
      return true

    case GHOSTTY_ACTION_PWD:
      let newPwd = string(from: action.action.pwd.pwd)
      if state.pwd != newPwd {
        state.pwd = newPwd
        if let surfaceView, surfaceView.window != nil {
          NSAccessibility.post(element: surfaceView, notification: .valueChanged)
          // VoiceOver does not reliably re-read the label on `.valueChanged` alone.
          // If the surface view's label falls back to PWD, post `.titleChanged` to trigger re-announcement.
          let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          if title.isEmpty {
            NSAccessibility.post(element: surfaceView, notification: .titleChanged)
          }
        }
      }
      return true

    case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
      let note = action.action.desktop_notification
      let title = string(from: note.title) ?? ""
      let body = string(from: note.body) ?? ""
      guard !(title.isEmpty && body.isEmpty) else { return true }
      onDesktopNotification?(title, body)
      return true

    default:
      return false
    }
  }

  private func handleCommandStatus(_ action: ghostty_action_s) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_PROGRESS_REPORT:
      let report = action.action.progress_report
      progressResetTask?.cancel()
      state.progressValue = report.progress == -1 ? nil : Int(report.progress)
      if report.state == GHOSTTY_PROGRESS_STATE_REMOVE {
        state.progressState = nil
        state.progressValue = nil
        progressResetTask = nil
      } else {
        state.progressState = report.state
        progressResetTask = Task { @MainActor [weak self] in
          try? await ContinuousClock().sleep(for: .seconds(15))
          guard let self, !Task.isCancelled else { return }
          self.state.progressState = nil
          self.state.progressValue = nil
          self.onProgressReport?(GHOSTTY_PROGRESS_STATE_REMOVE)
        }
      }
      onProgressReport?(report.state)
      return true

    case GHOSTTY_ACTION_COMMAND_FINISHED:
      let info = action.action.command_finished
      let exitCode = info.exit_code == -1 ? nil : Int(info.exit_code)
      state.commandExitCode = exitCode
      state.commandDuration = info.duration
      onCommandFinished?(exitCode)
      return true

    case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
      let info = action.action.child_exited
      state.childExitCode = info.exit_code
      state.childExitTimeMs = info.timetime_ms
      onChildExited?(info.exit_code)
      return true

    case GHOSTTY_ACTION_READONLY:
      state.readOnly = action.action.readonly
      return true

    case GHOSTTY_ACTION_RING_BELL:
      state.bellCount += 1
      return true

    default:
      return false
    }
  }

  /// Ghostty's `open` link action opens the matched text verbatim, so a bare
  /// ticket id would end up as `open CEN-9398` (and `repo#12` likewise). Claim the action for matches
  /// Supacool knows how to resolve and open the real URL ourselves.
  ///
  /// Links from terminal output (`osc8`, `unknown`) go through `UntrustedURL`, like
  /// Ghostty's own macOS app: since 1.4.0 the core's fallback opener refuses them on
  /// macOS, so returning `false` would make the click do nothing. Only `text`/`html`
  /// (Ghostty-originated, e.g. its config file) still fall back to the core opener.
  ///
  /// Returns `nil` when this isn't an open-URL action at all.
  private func handleOpenURL(_ action: ghostty_action_s) -> Bool? {
    guard action.tag == GHOSTTY_ACTION_OPEN_URL else { return nil }
    let openUrl = action.action.open_url
    let matched = string(from: openUrl.url, length: openUrl.len)
    state.openUrlKind = openUrl.kind
    state.openUrl = matched

    let isTerminalOutput =
      openUrl.kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8 || openUrl.kind == GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN
    guard let matched else { return isTerminalOutput }

    // An OSC 8 hyperlink already carries a real URL — never rewrite those.
    if openUrl.kind != GHOSTTY_ACTION_OPEN_URL_KIND_OSC8, let url = referenceURL(forMatched: matched) {
      NSWorkspace.shared.open(url)
      return true
    }
    guard isTerminalOutput else { return false }
    Self.openUntrustedURL(
      Self.untrustedTarget(forMatched: matched, isOSC8: openUrl.kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8)
    )
    // Always handled: `false` would hand the link to the core's (refusing) fallback.
    return true
  }

  /// Pastes dropped `text` via `paste` (ghostty_surface_paste_text) and reports it to
  /// `onInputTap` once it lands. Safe text is pasted inside that call. Unsafe text makes
  /// ghostty request confirmation from inside the same call (main thread, synchronous),
  /// where `GhosttyRuntime` claims the text with `takePendingDropPaste()` and taps it
  /// only if the user confirms.
  func pasteDroppedText(_ text: String, paste: (String) -> Void) {
    pendingDropPaste = text
    paste(text)
    // Not claimed by a confirmation request: ghostty pasted it already.
    if let landed = takePendingDropPaste() {
      onInputTap?(landed)
    }
  }

  func trackPasteRequest(_ requestBits: UInt) {
    pendingPasteRequests.insert(requestBits)
  }

  /// Removes a request once the user answered; false when it was already denied
  /// (the surface closed while the prompt was up), so it must not be touched again.
  func finishPasteRequest(_ requestBits: UInt) -> Bool {
    pendingPasteRequests.remove(requestBits) != nil
  }

  /// Hands over every unanswered request, for the close path to deny.
  func takePendingPasteRequests() -> [UInt] {
    defer { pendingPasteRequests.removeAll() }
    return Array(pendingPasteRequests)
  }

  /// Claims the in-flight drop for a paste confirmation (nil when the paste isn't a drop).
  func takePendingDropPaste() -> String? {
    defer { pendingDropPaste = nil }
    return pendingDropPaste
  }

  /// The value `UntrustedURL` should judge. A plain `link` match may be a bare
  /// path, which `UntrustedURL` rejects, so it becomes a file URL first (with `~`
  /// expanded). Values with unsafe characters stay unchanged so they are rejected
  /// before percent-encoding hides them. Mirrors Ghostty.App.openURL (v1.4.0).
  nonisolated static func untrustedTarget(forMatched matched: String, isOSC8: Bool) -> String {
    if isOSC8 || URL(string: matched)?.scheme != nil || UntrustedURL.containsUnsafeCharacters(matched) {
      return matched
    }
    return URL(filePath: NSString(string: matched).standardizingPath).absoluteString
  }

  private static func openUntrustedURL(_ value: String) {
    let target = UntrustedURL(value)
    switch target.decision {
    case .allow(let url) where ["http", "https"].contains(url.scheme?.lowercased()):
      WebBrowser.open(url)
    case .allow(let url):
      NSWorkspace.shared.open(url)
    case .confirm(let url):
      UntrustedURLAlert.presentConfirmation(for: url, displayString: target.displayString)
    case .deny(let reason):
      UntrustedURLAlert.presentBlock(reason: reason, displayString: target.displayString)
    }
  }

  private func referenceURL(forMatched matched: String) -> URL? {
    @Shared(.settingsFile) var settingsFile
    @Shared(.terminalReferenceCatalog) var catalog
    // Same key `SessionInfoPopover` reads through `@AppStorage`; read straight
    // from `UserDefaults` here because this is a plain class, not a view.
    let slug = UserDefaults.standard.string(forKey: "supacool.references.linearOrg") ?? ""
    return TerminalLinkRules.linearURL(
      forMatched: matched,
      teamKeys: GhosttyRuntime.configuredLinearTeamKeys(in: settingsFile),
      linearOrgSlug: slug
    ) ?? TerminalLinkRules.pullRequestURL(forMatched: matched, repositorySlugs: catalog.repositorySlugs)
  }

  private func handleMouseAndLink(_ action: ghostty_action_s) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_MOUSE_SHAPE:
      if state.mouseShape != action.action.mouse_shape {
        state.mouseShape = action.action.mouse_shape
      }
      surfaceView?.setMouseShape(action.action.mouse_shape)
      return true

    case GHOSTTY_ACTION_MOUSE_VISIBILITY:
      if state.mouseVisibility != action.action.mouse_visibility {
        state.mouseVisibility = action.action.mouse_visibility
      }
      surfaceView?.setMouseVisibility(action.action.mouse_visibility == GHOSTTY_MOUSE_VISIBLE)
      return true

    case GHOSTTY_ACTION_MOUSE_OVER_LINK:
      let link = action.action.mouse_over_link
      let url = string(from: link.url, length: link.len)
      if state.mouseOverLink != url {
        state.mouseOverLink = url
      }
      return true

    case GHOSTTY_ACTION_RENDERER_HEALTH:
      state.rendererHealth = action.action.renderer_health
      return true

    case GHOSTTY_ACTION_COLOR_CHANGE:
      let change = action.action.color_change
      state.colorChangeKind = change.kind
      state.colorChangeR = change.r
      state.colorChangeG = change.g
      state.colorChangeB = change.b
      return true

    default:
      return false
    }
  }

  private func handleSearchAndScroll(_ action: ghostty_action_s) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_SCROLLBAR:
      let scroll = action.action.scrollbar
      surfaceView?.updateScrollbar(
        total: scroll.total,
        offset: scroll.offset,
        length: scroll.len
      )
      return true

    case GHOSTTY_ACTION_START_SEARCH:
      let needle = string(from: action.action.start_search.needle) ?? ""
      if !needle.isEmpty {
        state.searchNeedle = needle
      } else if state.searchNeedle == nil {
        state.searchNeedle = ""
      }
      state.searchTotal = nil
      state.searchSelected = nil
      state.searchFocusCount += 1
      return true

    case GHOSTTY_ACTION_END_SEARCH:
      state.searchNeedle = nil
      state.searchTotal = nil
      state.searchSelected = nil
      return true

    case GHOSTTY_ACTION_SEARCH_TOTAL:
      let total = action.action.search_total.total
      state.searchTotal = total < 0 ? nil : Int(total)
      return true

    case GHOSTTY_ACTION_SEARCH_SELECTED:
      let selected = action.action.search_selected.selected
      state.searchSelected = selected < 0 ? nil : Int(selected)
      return true

    default:
      return false
    }
  }

  private func handleSizeAndKey(_ action: ghostty_action_s) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_SIZE_LIMIT:
      let sizeLimit = action.action.size_limit
      state.sizeLimitMinWidth = sizeLimit.min_width
      state.sizeLimitMinHeight = sizeLimit.min_height
      state.sizeLimitMaxWidth = sizeLimit.max_width
      state.sizeLimitMaxHeight = sizeLimit.max_height
      return true

    case GHOSTTY_ACTION_INITIAL_SIZE:
      let initial = action.action.initial_size
      state.initialSizeWidth = initial.width
      state.initialSizeHeight = initial.height
      return true

    case GHOSTTY_ACTION_CELL_SIZE:
      let cell = action.action.cell_size
      surfaceView?.updateCellSize(width: cell.width, height: cell.height)
      return true

    case GHOSTTY_ACTION_RESET_WINDOW_SIZE:
      state.resetWindowSizeCount += 1
      return true

    case GHOSTTY_ACTION_KEY_SEQUENCE:
      let seq = action.action.key_sequence
      state.keySequenceActive = seq.active
      state.keySequenceTrigger = seq.trigger
      return true

    case GHOSTTY_ACTION_KEY_TABLE:
      let table = action.action.key_table
      state.keyTableTag = table.tag
      switch table.tag {
      case GHOSTTY_KEY_TABLE_ACTIVATE:
        state.keyTableName = string(
          from: table.value.activate.name, length: table.value.activate.len)
        state.keyTableDepth += 1
      case GHOSTTY_KEY_TABLE_DEACTIVATE:
        state.keyTableName = nil
        if state.keyTableDepth > 0 {
          state.keyTableDepth -= 1
        }
      case GHOSTTY_KEY_TABLE_DEACTIVATE_ALL:
        state.keyTableName = nil
        state.keyTableDepth = 0
      default:
        state.keyTableName = nil
      }
      return true

    default:
      return false
    }
  }

  private func handleConfigAndShell(_ action: ghostty_action_s) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_SECURE_INPUT:
      state.secureInput = action.action.secure_input
      switch action.action.secure_input {
      case GHOSTTY_SECURE_INPUT_ON:
        surfaceView?.passwordInput = true
      case GHOSTTY_SECURE_INPUT_OFF:
        surfaceView?.passwordInput = false
      case GHOSTTY_SECURE_INPUT_TOGGLE:
        surfaceView?.passwordInput.toggle()
      default:
        break
      }
      return true

    case GHOSTTY_ACTION_FLOAT_WINDOW:
      state.floatWindow = action.action.float_window
      return true

    case GHOSTTY_ACTION_RELOAD_CONFIG:
      state.reloadConfigSoft = action.action.reload_config.soft
      return true

    case GHOSTTY_ACTION_CONFIG_CHANGE:
      state.configChangeCount += 1
      return true

    case GHOSTTY_ACTION_OPEN_CONFIG:
      state.openConfigCount += 1
      return true

    case GHOSTTY_ACTION_PRESENT_TERMINAL:
      state.presentTerminalCount += 1
      return true
    case GHOSTTY_ACTION_QUIT_TIMER:
      state.quitTimer = action.action.quit_timer
      return true

    default:
      return false
    }
  }

  private func string(from pointer: UnsafePointer<CChar>?) -> String? {
    guard let pointer else { return nil }
    return String(cString: pointer)
  }

  private func string(from pointer: UnsafePointer<CChar>?, length: Int) -> String? {
    guard let pointer, length > 0 else { return nil }
    let data = Data(bytes: pointer, count: length)
    return String(data: data, encoding: .utf8)
  }

  private func string(from pointer: UnsafePointer<CChar>?, length: UInt) -> String? {
    string(from: pointer, length: Int(length))
  }

  private func string(from pointer: UnsafePointer<CChar>?, length: UInt64) -> String? {
    string(from: pointer, length: Int(length))
  }
}
