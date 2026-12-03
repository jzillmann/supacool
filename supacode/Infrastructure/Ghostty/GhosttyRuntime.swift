import AppKit
import Combine
import GhosttyKit
import Sharing
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

final class GhosttyRuntime {
  private static let logger = SupaLogger("Ghostty")

  final class SurfaceReference {
    let surface: ghostty_surface_t
    var isValid = true

    init(_ surface: ghostty_surface_t) {
      self.surface = surface
    }

    func invalidate() {
      isValid = false
    }
  }

  private var config: ghostty_config_t?
  private(set) var app: ghostty_app_t?
  private var observers: [NSObjectProtocol] = []
  private var surfaceRefs: [SurfaceReference] = []
  private var lastColorScheme: ghostty_color_scheme_e?
  private var referenceCatalogObservation: AnyCancellable?
  /// The reference link/color rules the live config was built with, so a
  /// catalog update that changes nothing visible doesn't reload ghostty.
  private var appliedReferenceRules = ""
  /// Last terminal keystroke or scroll timestamp. Used to defer expensive
  /// `reloadAppConfig()` calls until the user stops actively typing/scrolling
  /// so background PR/Linear updates never freeze the active terminal mid-input.
  private var lastUserInteractionAt: ContinuousClock.Instant?
  private var deferredReferenceReloadTask: Task<Void, Never>?
  var onConfigChange: (() -> Void)?

  init() {
    guard let config = Self.loadConfig() else {
      preconditionFailure("ghostty_config_new failed")
    }
    self.config = config

    var runtimeConfig = ghostty_runtime_config_s(
      userdata: Unmanaged.passUnretained(self).toOpaque(),
      supports_selection_clipboard: true,
      wakeup_cb: { @Sendable userdata in
        GhosttyRuntime.wakeupCallback(userdata)
      },
      action_cb: { @Sendable app, target, action in
        GhosttyRuntime.actionCallback(app, target, action)
      },
      read_clipboard_cb: { @Sendable userdata, location, state, mimes, mimesLen, list in
        GhosttyRuntime.readClipboardCallback(userdata, location, state, mimes, mimesLen, list)
      },
      confirm_read_clipboard_cb: { @Sendable userdata, confirm, state, request in
        GhosttyRuntime.confirmReadClipboardCallback(userdata, confirm, state, request)
      },
      write_clipboard_cb: { @Sendable userdata, location, content, len, confirm in
        GhosttyRuntime.writeClipboardCallback(userdata, location, content, len, confirm)
      },
      close_surface_cb: { @Sendable userdata, processAlive in
        GhosttyRuntime.closeSurfaceCallback(userdata, processAlive)
      }
    )

    guard let app = ghostty_app_new(&runtimeConfig, config) else {
      preconditionFailure("ghostty_app_new failed")
    }
    self.app = app
    appliedReferenceRules = Self.currentReferenceRules()
    observeReferenceCatalog()

    let center = NotificationCenter.default
    observers.append(
      center.addObserver(
        forName: NSApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.setAppFocus(true)
        }
      })
    observers.append(
      center.addObserver(
        forName: NSApplication.didResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.setAppFocus(false)
        }
      })
    observers.append(
      center.addObserver(
        forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let app = self?.app else { return }
          ghostty_app_keyboard_changed(app)
        }
      })
  }

  isolated deinit {
    deferredReferenceReloadTask?.cancel()
    let center = NotificationCenter.default
    for observer in observers {
      center.removeObserver(observer)
    }
    if let app {
      ghostty_app_free(app)
    }
    if let config {
      ghostty_config_free(config)
    }
  }

  func setAppFocus(_ focused: Bool) {
    if let app {
      ghostty_app_set_focus(app, focused)
    }
  }

  func tick() {
    if let app {
      ghostty_app_tick(app)
    }
  }

  func setColorScheme(_ scheme: ColorScheme) {
    guard let app else { return }
    let ghosttyScheme: ghostty_color_scheme_e =
      scheme == .dark
      ? GHOSTTY_COLOR_SCHEME_DARK
      : GHOSTTY_COLOR_SCHEME_LIGHT
    guard lastColorScheme != ghosttyScheme else { return }
    lastColorScheme = ghosttyScheme
    ghostty_app_set_color_scheme(app, ghosttyScheme)
    applyColorSchemeToSurfaces(ghosttyScheme)
  }

  func registerSurface(_ surface: ghostty_surface_t) -> SurfaceReference {
    let ref = SurfaceReference(surface)
    surfaceRefs.append(ref)
    surfaceRefs = surfaceRefs.filter { $0.isValid }
    if let lastColorScheme {
      ghostty_surface_set_color_scheme(surface, lastColorScheme)
    }
    return ref
  }

  func unregisterSurface(_ ref: SurfaceReference) {
    ref.invalidate()
    surfaceRefs = surfaceRefs.filter { $0.isValid }
  }

  /// Reloads the full app config from disk and re-applies the current color scheme.
  func reloadAppConfig() {
    guard let app else {
      Self.logger.warning("Cannot reload app config: Ghostty app instance is nil.")
      return
    }
    var target = ghostty_target_s()
    target.tag = GHOSTTY_TARGET_APP
    guard let config = Self.loadConfig() else {
      Self.logger.warning("Failed to reload app config.")
      return
    }
    applyConfig(config, target: target, app: app)
    ghostty_config_free(config)
  }

  func reloadConfig(soft: Bool, target: ghostty_target_s) {
    guard let app else { return }
    if soft, let config {
      guard let clone = ghostty_config_clone(config) else { return }
      applyConfig(clone, target: target, app: app)
      ghostty_config_free(clone)
      return
    }
    guard let config = Self.loadConfig() else { return }
    applyConfig(config, target: target, app: app)
    ghostty_config_free(config)
  }

  private func applyConfig(
    _ config: ghostty_config_t,
    target: ghostty_target_s,
    app: ghostty_app_t
  ) {
    switch target.tag {
    case GHOSTTY_TARGET_APP:
      ghostty_app_update_config(app, config)
    case GHOSTTY_TARGET_SURFACE:
      guard let surface = target.target.surface else { return }
      ghostty_surface_update_config(surface, config)
    default:
      return
    }
  }

  private func applyColorSchemeToSurfaces(_ scheme: ghostty_color_scheme_e) {
    for ref in surfaceRefs where ref.isValid {
      ghostty_surface_set_color_scheme(ref.surface, scheme)
    }
  }

  private static func runtime(from userdata: UnsafeMutableRawPointer?) -> GhosttyRuntime? {
    guard let userdata else { return nil }
    return Unmanaged<GhosttyRuntime>.fromOpaque(userdata).takeUnretainedValue()
  }

  private static func runtime(fromApp app: ghostty_app_t) -> GhosttyRuntime? {
    guard let userdata = ghostty_app_userdata(app) else { return nil }
    return runtime(from: userdata)
  }

  private static func surfaceBridge(fromUserdata userdata: UnsafeMutableRawPointer?)
    -> GhosttySurfaceBridge?
  {
    guard let userdata else { return nil }
    return Unmanaged<GhosttySurfaceBridge>.fromOpaque(userdata).takeUnretainedValue()
  }

  private static func surfaceBridge(fromSurface surface: ghostty_surface_t?)
    -> GhosttySurfaceBridge?
  {
    guard let surface, let userdata = ghostty_surface_userdata(surface) else { return nil }
    return Unmanaged<GhosttySurfaceBridge>.fromOpaque(userdata).takeUnretainedValue()
  }

  private nonisolated static let wakeupScheduled = Atomic<Bool>(false)

  private nonisolated static func wakeupCallback(_ userdata: UnsafeMutableRawPointer?) {
    let userdataBits = userdata.map { UInt(bitPattern: $0) }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        wakeup(userdataBits: userdataBits)
      }
      return
    }
    guard !wakeupScheduled.exchange(true, ordering: .acquiringAndReleasing) else { return }
    DispatchQueue.main.async {
      wakeupScheduled.store(false, ordering: .releasing)
      MainActor.assumeIsolated {
        wakeup(userdataBits: userdataBits)
      }
    }
  }

  private nonisolated static func actionCallback(
    _ app: ghostty_app_t?,
    _ target: ghostty_target_s,
    _ action: ghostty_action_s
  ) -> Bool {
    guard let app else { return false }
    let appBits = UInt(bitPattern: app)
    if Thread.isMainThread {
      return MainActor.assumeIsolated {
        handleAction(appBits: appBits, target: target, action: action)
      }
    }
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        _ = handleAction(appBits: appBits, target: target, action: action)
      }
    }
    return false
  }

  private nonisolated static func readClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ state: UnsafeMutableRawPointer?,
    _ mimes: UnsafePointer<UnsafePointer<CChar>?>?,
    _ mimesLen: Int,
    _ list: Bool
  ) -> ghostty_clipboard_read_result_e {
    let userdataBits = userdata.map { UInt(bitPattern: $0) }
    let stateBits = state.map { UInt(bitPattern: $0) }
    // The C array is only valid for the duration of this call, so copy it
    // before any thread hop.
    var requestedMimes: [String] = []
    if let mimes {
      for index in 0..<mimesLen {
        guard let ptr = mimes[index] else { continue }
        requestedMimes.append(String(cString: ptr))
      }
    }
    if Thread.isMainThread {
      return MainActor.assumeIsolated {
        readClipboard(
          userdataBits: userdataBits,
          location: location,
          stateBits: stateBits,
          requestedMimes: requestedMimes,
          list: list
        )
      }
    }
    return DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        readClipboard(
          userdataBits: userdataBits,
          location: location,
          stateBits: stateBits,
          requestedMimes: requestedMimes,
          list: list
        )
      }
    }
  }

  private nonisolated static func confirmReadClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ confirm: UnsafePointer<ghostty_clipboard_confirm_s>?,
    _ state: UnsafeMutableRawPointer?,
    _ request: ghostty_clipboard_request_e
  ) {
    guard let confirm else { return }
    // Copy the borrowed C payload before hopping threads; libghostty owns it
    // only for the duration of this call.
    let value = ClipboardPayload(confirm.pointee)
    let userdataBits = userdata.map { UInt(bitPattern: $0) }
    let stateBits = state.map { UInt(bitPattern: $0) }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        confirmReadClipboard(
          userdataBits: userdataBits,
          value: value,
          stateBits: stateBits,
          request: request
        )
      }
      return
    }
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        confirmReadClipboard(
          userdataBits: userdataBits,
          value: value,
          stateBits: stateBits,
          request: request
        )
      }
    }
  }

  private nonisolated static func writeClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ content: UnsafePointer<ghostty_clipboard_content_s>?,
    _ len: Int,
    _ confirm: Bool
  ) {
    _ = userdata
    guard let content, len > 0 else { return }
    let items: [(mime: String, data: String)] = (0..<len).compactMap { index in
      let item = content.advanced(by: index).pointee
      guard let mimePtr = item.mime, let dataPtr = item.data else { return nil }
      return (mime: String(cString: mimePtr), data: String(cString: dataPtr))
    }
    guard !items.isEmpty else { return }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        writeClipboard(
          location: location,
          items: items,
          confirm: confirm
        )
      }
      return
    }
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        writeClipboard(
          location: location,
          items: items,
          confirm: confirm
        )
      }
    }
  }

  private nonisolated static func closeSurfaceCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ processAlive: Bool
  ) {
    let userdataBits = userdata.map { UInt(bitPattern: $0) }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        closeSurface(userdataBits: userdataBits, processAlive: processAlive)
      }
      return
    }
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        closeSurface(userdataBits: userdataBits, processAlive: processAlive)
      }
    }
  }

  private static func wakeup(userdataBits: UInt?) {
    let userdata = userdataBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
    guard let runtime = runtime(from: userdata) else { return }
    runtime.tick()
  }

  private static func handleAction(
    appBits: UInt,
    target: ghostty_target_s,
    action: ghostty_action_s
  ) -> Bool {
    guard let app = ghostty_app_t(bitPattern: appBits) else { return false }
    if let runtime = runtime(fromApp: app) {
      if action.tag == GHOSTTY_ACTION_CONFIG_CHANGE, target.tag == GHOSTTY_TARGET_APP {
        let config = action.action.config_change.config
        guard let clone = ghostty_config_clone(config) else { return false }
        runtime.setConfig(clone)
        runtime.onConfigChange?()
        NotificationCenter.default.post(name: .ghosttyRuntimeConfigDidChange, object: runtime)
      }
      if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG {
        let soft = action.action.reload_config.soft
        runtime.reloadConfig(soft: soft, target: target)
      }
    }
    guard target.tag == GHOSTTY_TARGET_SURFACE else { return false }
    guard let surface = target.target.surface else { return false }
    guard let bridge = surfaceBridge(fromSurface: surface) else { return false }
    return bridge.handleAction(target: target, action: action)
  }

  /// Supacool only ever serves the clipboard as text, so a read is answered
  /// with a single `text/plain` representation for whichever text MIME the
  /// core asked for.
  private static let clipboardTextMime = "text/plain"

  private static func readClipboard(
    userdataBits: UInt?,
    location: ghostty_clipboard_e,
    stateBits: UInt?,
    requestedMimes: [String],
    list: Bool
  ) -> ghostty_clipboard_read_result_e {
    let userdata = userdataBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
    let state = stateBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
    guard let bridge = surfaceBridge(fromUserdata: userdata), let surface = bridge.surface else {
      return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
    }
    guard let pasteboard = NSPasteboard.ghostty(location) else {
      return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
    }

    // Serve the first text MIME the core asked for (an empty request list
    // means "whatever you have"), echoing its exact spelling back so the
    // core can match it.
    let servedMime =
      requestedMimes.isEmpty
      ? clipboardTextMime
      : requestedMimes.first { $0.hasPrefix("text/") || $0 == "*/*" }
    var contents: [ClipboardPayload.Content] = []
    if let servedMime, let value = pasteboard.getOpinionatedStringContents() {
      contents.append(.init(mime: servedMime == "*/*" ? clipboardTextMime : servedMime, data: Data(value.utf8)))
    }
    let available = list ? [clipboardTextMime] : []
    guard !contents.isEmpty || list else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }

    completeClipboardRequest(
      surface,
      payload: .init(contents: contents, available: available),
      state: state,
      confirmed: false
    )
    return GHOSTTY_CLIPBOARD_READ_STARTED
  }

  /// Only an unsafe paste (ghostty's paste protection: ⌘V or a drop of text that
  /// would run commands) asks the user. Supacool auto-approves the other clipboard
  /// requests libghostty wants confirmed (OSC 52 and friends), as it always has.
  nonisolated static func asksUserToConfirm(_ request: ghostty_clipboard_request_e) -> Bool {
    request == GHOSTTY_CLIPBOARD_REQUEST_PASTE
  }

  /// Completes with exactly the payload libghostty handed us, so the clipboard is
  /// never re-read. A cancelled paste is denied, so nothing reaches the terminal.
  private static func confirmReadClipboard(
    userdataBits: UInt?,
    value: ClipboardPayload,
    stateBits: UInt?,
    request: ghostty_clipboard_request_e
  ) {
    let userdata = userdataBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
    let state = stateBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
    guard let bridge = surfaceBridge(fromUserdata: userdata), let surface = bridge.surface else {
      return
    }
    guard asksUserToConfirm(request), let stateBits else {
      completeClipboardRequest(surface, payload: value, state: state, confirmed: true)
      return
    }
    // Claim a drop now (this runs inside ghostty_surface_paste_text); it reaches
    // the transcript only if the user confirms.
    let droppedText = bridge.takePendingDropPaste()
    let text =
      value.contents.first { $0.mime == "text/plain" }.flatMap { String(data: $0.data, encoding: .utf8) } ?? ""
    // Tracked so closing the terminal while the prompt is up still denies (frees) it.
    bridge.trackPasteRequest(stateBits)
    PasteConfirmationAlert.present(text: text) { confirmed in
      guard bridge.finishPasteRequest(stateBits), let surface = bridge.surface else { return }
      let state = UnsafeMutableRawPointer(bitPattern: stateBits)
      guard confirmed else {
        ghostty_surface_deny_clipboard_request(surface, state)
        return
      }
      completeClipboardRequest(surface, payload: value, state: state, confirmed: true)
      if let droppedText { bridge.onInputTap?(droppedText) }
    }
  }

  /// A clipboard read payload copied out of libghostty's borrowed C memory so
  /// it can survive a thread hop and be handed back on completion.
  nonisolated struct ClipboardPayload: Sendable {
    struct Content: Sendable {
      let mime: String
      let data: Data
    }

    var contents: [Content] = []
    var available: [String] = []

    init(contents: [Content] = [], available: [String] = []) {
      self.contents = contents
      self.available = available
    }

    init(_ confirm: ghostty_clipboard_confirm_s) {
      if let raw = confirm.contents {
        for index in 0..<confirm.contents_len {
          let content = raw[index]
          guard let mime = content.mime else { continue }
          let data = content.len > 0 ? Data(bytes: content.data, count: content.len) : Data()
          contents.append(.init(mime: String(cString: mime), data: data))
        }
      }
      if let raw = confirm.available {
        for index in 0..<confirm.available_len {
          guard let ptr = raw[index] else { continue }
          available.append(String(cString: ptr))
        }
      }
    }
  }

  /// Copies `payload` into C memory that stays alive for the duration of the
  /// call and completes the pending read.
  private static func completeClipboardRequest(
    _ surface: ghostty_surface_t,
    payload: ClipboardPayload,
    state: UnsafeMutableRawPointer?,
    confirmed: Bool,
    remember: Bool = false
  ) {
    var cStrings: [UnsafeMutablePointer<CChar>] = []
    var cDatas: [UnsafeMutableRawPointer] = []
    defer {
      cStrings.forEach { free($0) }
      cDatas.forEach { $0.deallocate() }
    }

    var cContents: [ghostty_clipboard_content_s] = []
    for entry in payload.contents {
      guard let mime = strdup(entry.mime) else { continue }
      cStrings.append(mime)
      let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(entry.data.count, 1), alignment: 1)
      cDatas.append(buffer)
      entry.data.withUnsafeBytes { source in
        if let base = source.baseAddress { buffer.copyMemory(from: base, byteCount: source.count) }
      }
      cContents.append(
        ghostty_clipboard_content_s(
          mime: mime,
          data: buffer.assumingMemoryBound(to: CChar.self),
          len: entry.data.count
        )
      )
    }

    var cAvailable: [UnsafePointer<CChar>?] = []
    for mime in payload.available {
      guard let string = strdup(mime) else { continue }
      cStrings.append(string)
      cAvailable.append(UnsafePointer(string))
    }

    cContents.withUnsafeBufferPointer { contentsBuffer in
      cAvailable.withUnsafeBufferPointer { availableBuffer in
        var complete = ghostty_clipboard_complete_s(
          contents: contentsBuffer.baseAddress,
          contents_len: contentsBuffer.count,
          available: availableBuffer.baseAddress,
          available_len: availableBuffer.count,
          confirmed: confirmed,
          remember: remember
        )
        ghostty_surface_complete_clipboard_request(surface, &complete, state)
      }
    }
  }

  private static func writeClipboard(
    location: ghostty_clipboard_e,
    items: [(mime: String, data: String)],
    confirm: Bool
  ) {
    _ = confirm

    guard let pasteboard = NSPasteboard.ghostty(location) else { return }
    let types = items.compactMap { NSPasteboard.PasteboardType(mimeType: $0.mime) }
    pasteboard.declareTypes(types, owner: nil)
    for item in items {
      guard let type = NSPasteboard.PasteboardType(mimeType: item.mime) else { continue }
      pasteboard.setString(item.data, forType: type)
    }
  }

  private static func closeSurface(userdataBits: UInt?, processAlive: Bool) {
    let userdata = userdataBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
    guard let bridge = surfaceBridge(fromUserdata: userdata) else { return }
    bridge.closeSurface(processAlive: processAlive)
  }

  private func setConfig(_ config: ghostty_config_t) {
    if let existing = self.config {
      ghostty_config_free(existing)
    }
    self.config = config
  }

  private static func loadConfig() -> ghostty_config_t? {
    @Shared(.settingsFile) var settingsFile
    guard let config = ghostty_config_new() else { return nil }
    ghostty_config_load_default_files(config)
    ghostty_config_load_recursive_files(config)
    ghostty_config_load_cli_args(config)
    loadBundledOverrides(into: config, settings: settingsFile)
    loadBundledTheme(into: config, enabled: settingsFile.global.terminalThemeSyncEnabled)
    ghostty_config_finalize(config)
    return config
  }

  /// Applies Supacool-specific config (padding, ticket/PR links and their
  /// state colors) that takes precedence over user settings.
  private static func loadBundledOverrides(into config: ghostty_config_t, settings: SettingsFile) {
    let defaults =
      "window-padding-x = 14\nwindow-padding-y = 12,0\n"
      + referenceRules(settings: settings)
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("supacool-defaults.conf")
    do {
      try defaults.write(to: tempURL, atomically: true, encoding: .utf8)
    } catch {
      logger.warning("Failed to write bundled defaults: \(error.localizedDescription)")
      return
    }
    tempURL.path.withCString { ghostty_config_load_file(config, $0) }
  }

  /// Ticket and PR `link` rules plus the `link-color` rules that tint them by
  /// state, from the board's `terminalReferenceCatalog`.
  private static func referenceRules(settings: SettingsFile) -> String {
    @Shared(.terminalReferenceCatalog) var catalog
    return TerminalLinkRules.configLines(
      teamKeys: configuredLinearTeamKeys(in: settings),
      repositorySlugs: catalog.repositorySlugs
    )
      + TerminalLinkRules.colorConfigLines(catalog: catalog, toneHex: referenceToneHex)
  }

  private static func currentReferenceRules() -> String {
    @Shared(.settingsFile) var settingsFile
    return referenceRules(settings: settingsFile)
  }

  /// System colors resolved for the current appearance. The config is
  /// rebuilt on every light/dark switch (`GhosttyColorSchemeSyncView`), so
  /// the tint follows the theme.
  private static func referenceToneHex(_ tone: TerminalReferenceCatalog.Tone) -> String {
    let color: NSColor =
      switch tone {
      case .green: .systemGreen
      case .yellow: .systemYellow
      case .orange: .systemOrange
      case .red: .systemRed
      case .purple: .systemPurple
      case .blue: .systemBlue
      case .gray: .systemGray
      }
    var resolved = color
    (NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
      resolved = color.usingColorSpace(.sRGB) ?? color
    }
    let red = Int((resolved.redComponent * 255).rounded())
    let green = Int((resolved.greenComponent * 255).rounded())
    let blue = Int((resolved.blueComponent * 255).rounded())
    return String(format: "#%02x%02x%02x", red, green, blue)
  }

  /// Shortest time between two reloads for reference rules.
  ///
  /// A reload is expensive and runs on the main thread: it re-reads the
  /// user's config from disk, and every surface recompiles its `link` and
  /// `link-color` regexes. With a busy board (dozens of surfaces, PRs whose
  /// checks keep moving) a 1s debounce reloaded about once a second and took
  /// half of the main thread, which made terminal scrolling stutter. Even
  /// throttled, one reload still blocks the main thread for a second or more
  /// on a busy board, so colors may lag a PR's state by up to a minute.
  static let referenceReloadInterval: DispatchQueue.SchedulerTimeType.Stride = .seconds(60)

  /// Quiet window after the last terminal keypress or scroll event before an
  /// automated reference-rule config reload is allowed to block `@MainActor`.
  static let referenceReloadQuietWindow: Duration = .seconds(5)

  /// Called on terminal `keyDown` / `scrollWheel` (cheap monotonic timestamp)
  /// so background PR/Linear catalog refreshes wait for an idle moment before
  /// calling `ghostty_app_update_config`.
  func noteUserInteraction() {
    lastUserInteractionAt = .now
  }

  /// Reload ghostty when the board learns something that changes the
  /// reference rules (a new repo, a ticket moving to review, a PR going
  /// green). Debounced, because PR fetches land in bursts, then throttled to
  /// `referenceReloadInterval`, and deferred while the user is actively
  /// typing or scrolling in a terminal.
  private func observeReferenceCatalog() {
    @Shared(.terminalReferenceCatalog) var catalog
    referenceCatalogObservation = $catalog.publisher
      .removeDuplicates()
      .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
      .throttle(for: Self.referenceReloadInterval, scheduler: DispatchQueue.main, latest: true)
      .sink { [weak self] _ in
        MainActor.assumeIsolated {
          self?.applyOrDeferReferenceReload()
        }
      }
  }

  private func applyOrDeferReferenceReload() {
    let rules = Self.currentReferenceRules()
    guard rules != appliedReferenceRules else { return }

    if let lastInteraction = lastUserInteractionAt {
      let elapsed = lastInteraction.duration(to: .now)
      if elapsed < Self.referenceReloadQuietWindow {
        let remaining = Self.referenceReloadQuietWindow - elapsed
        deferredReferenceReloadTask?.cancel()
        deferredReferenceReloadTask = Task { [weak self] in
          do {
            try await ContinuousClock().sleep(for: remaining)
          } catch {
            return
          }
          guard let self else { return }
          await MainActor.run {
            self.deferredReferenceReloadTask = nil
            self.applyOrDeferReferenceReload()
          }
        }
        return
      }
    }

    deferredReferenceReloadTask?.cancel()
    deferredReferenceReloadTask = nil
    appliedReferenceRules = rules
    Self.logger.info("Reference rules changed, reloading config (\(rules.utf8.count) bytes)")
    reloadAppConfig()
  }

  /// Union of every repo's configured Linear team keys. The ghostty config is
  /// app-global while the keys are per-repo, so a ticket id is clickable in any
  /// terminal as long as some repo claims its prefix.
  static func configuredLinearTeamKeys(in settings: SettingsFile) -> Set<String> {
    settings.repositories.values.reduce(into: Set<String>()) { keys, repository in
      keys.formUnion(parseLinearTeamKeys(repository.linearTeamKeys))
    }
  }

  /// When terminal theme sync is enabled, loads the bundled Supacool
  /// light/dark theme, overriding any user-configured theme. When disabled, the user's Ghostty theme is preserved.
  private static func loadBundledTheme(into config: ghostty_config_t, enabled: Bool) {
    guard enabled else { return }
    guard
      let lightPath = Bundle.main.path(forResource: "Supacool Light", ofType: nil),
      let darkPath = Bundle.main.path(forResource: "Supacool Dark", ofType: nil)
    else {
      assertionFailure("Bundled Supacool themes missing from app bundle.")
      logger.warning("Bundled Supacool themes missing from app bundle.")
      return
    }
    let line = "theme = light:\(lightPath),dark:\(darkPath)\n"
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("supacool-theme.conf")
    do {
      try line.write(to: tempURL, atomically: true, encoding: .utf8)
    } catch {
      logger.warning("Failed to write bundled theme config: \(error.localizedDescription)")
      return
    }
    tempURL.path.withCString { ghostty_config_load_file(config, $0) }
  }

  func keyboardShortcut(for action: String) -> KeyboardShortcut? {
    guard let config else { return nil }
    let trigger = ghostty_config_trigger(config, action, UInt(action.lengthOfBytes(using: .utf8)))
    return Self.keyboardShortcut(for: trigger)
  }

  func commandPaletteEntries() -> [GhosttyCommand] {
    guard let config else { return [] }
    var value = ghostty_config_command_list_s()
    let key = "command-palette-entry"
    guard ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8))) else {
      return []
    }
    guard value.len > 0, let commands = value.commands else { return [] }
    let buffer = UnsafeBufferPointer(start: commands, count: Int(value.len))
    return buffer.map(GhosttyCommand.init(cValue:))
  }

  func focusFollowsMouse() -> Bool {
    guard let config else { return false }
    var value = false
    let key = "focus-follows-mouse"
    _ = ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8)))
    return value
  }

  func shouldShowScrollbar() -> Bool {
    guard let config else { return true }
    var valuePtr: UnsafePointer<CChar>?
    let key = "scrollbar"
    if ghostty_config_get(config, &valuePtr, key, UInt(key.lengthOfBytes(using: .utf8))),
      let ptr = valuePtr
    {
      return String(cString: ptr) != "never"
    }
    return true
  }

  func splitPreserveZoomOnNavigation() -> Bool {
    guard let config else { return false }
    var value: CUnsignedInt = 0
    let key = "split-preserve-zoom"
    guard ghostty_config_get(config, &value, key, UInt(key.count)) else { return false }
    // Ghostty's C API bitcasts packed structs into c_uint; the first field maps to bit 0.
    // https://github.com/ghostty-org/ghostty/blob/6057f8d/src/config/c_get.zig#L74-L84
    // https://github.com/ghostty-org/ghostty/blob/6057f8d/src/config/c_get.zig#L226-L240
    return value & (1 << 0) != 0
  }

  func backgroundOpacity() -> Double {
    guard let config else { return 1 }
    var value: Double = 1
    let key = "background-opacity"
    _ = ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8)))
    return min(max(value, 0.001), 1)
  }

  // The `unfocused-split-opacity` config value is the *visible* opacity of
  // the unfocused pane, so the dimming overlay uses `1 - value`.
  func unfocusedSplitOverlayOpacity() -> Double {
    guard let config else { return 0 }
    var value: Double = 0.85
    let key = "unfocused-split-opacity"
    _ = ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8)))
    return min(max(1 - value, 0), 1)
  }

  // Returns nil when both `unfocused-split-fill` and `background` lookups
  // fail so the caller can distinguish "use default" from "render black",
  // matching the pattern used by `backgroundColorFromConfig`.
  func unfocusedSplitFill() -> Color? {
    guard let config else { return nil }
    var color = ghostty_config_color_s()
    let fillKey = "unfocused-split-fill"
    if ghostty_config_get(config, &color, fillKey, UInt(fillKey.lengthOfBytes(using: .utf8))) {
      return Color(nsColor: NSColor(ghostty: color))
    }
    let bgKey = "background"
    if ghostty_config_get(config, &color, bgKey, UInt(bgKey.lengthOfBytes(using: .utf8))) {
      return Color(nsColor: NSColor(ghostty: color))
    }
    Self.logger.warning(
      "Ghostty config missing both 'unfocused-split-fill' and 'background'; skipping overlay."
    )
    return nil
  }

  func backgroundColor() -> NSColor {
    backgroundColorFromConfig() ?? NSColor.windowBackgroundColor
  }

  func scrollbarAppearanceName() -> NSAppearance.Name {
    backgroundColor().isLightColor ? .aqua : .darkAqua
  }

  private func backgroundColorFromConfig() -> NSColor? {
    guard let config else { return nil }
    var color: ghostty_config_color_s = .init()
    let key = "background"
    if !ghostty_config_get(config, &color, key, UInt(key.lengthOfBytes(using: .utf8))) {
      return nil
    }
    return NSColor(ghostty: color)
  }

  private static func keyboardShortcut(for trigger: ghostty_input_trigger_s) -> KeyboardShortcut? {
    let key: KeyEquivalent
    switch trigger.tag {
    case GHOSTTY_TRIGGER_PHYSICAL:
      guard let equiv = keyToEquivalent[trigger.key.physical] else { return nil }
      key = equiv
    case GHOSTTY_TRIGGER_UNICODE:
      guard let scalar = UnicodeScalar(trigger.key.unicode) else { return nil }
      key = KeyEquivalent(Character(scalar))
    case GHOSTTY_TRIGGER_CATCH_ALL:
      return nil
    default:
      return nil
    }
    return KeyboardShortcut(key, modifiers: eventModifiers(mods: trigger.mods))
  }

  private static func eventModifiers(mods: ghostty_input_mods_e) -> EventModifiers {
    var flags: EventModifiers = []
    if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
    if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
    if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
    if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
    return flags
  }

  private static let keyToEquivalent: [ghostty_input_key_e: KeyEquivalent] = [
    GHOSTTY_KEY_ARROW_UP: .upArrow,
    GHOSTTY_KEY_ARROW_DOWN: .downArrow,
    GHOSTTY_KEY_ARROW_LEFT: .leftArrow,
    GHOSTTY_KEY_ARROW_RIGHT: .rightArrow,
    GHOSTTY_KEY_HOME: .home,
    GHOSTTY_KEY_END: .end,
    GHOSTTY_KEY_DELETE: .delete,
    GHOSTTY_KEY_PAGE_UP: .pageUp,
    GHOSTTY_KEY_PAGE_DOWN: .pageDown,
    GHOSTTY_KEY_ESCAPE: .escape,
    GHOSTTY_KEY_ENTER: .return,
    GHOSTTY_KEY_TAB: .tab,
    GHOSTTY_KEY_BACKSPACE: .delete,
    GHOSTTY_KEY_SPACE: .space,
  ]
}

extension Notification.Name {
  static let ghosttyRuntimeConfigDidChange = Notification.Name("ghosttyRuntimeConfigDidChange")
}

extension NSColor {
  fileprivate var isLightColor: Bool {
    luminance > 0.5
  }

  fileprivate var luminance: Double {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var alpha: CGFloat = 0
    guard let rgb = usingColorSpace(.sRGB) else { return 0 }
    rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    return (0.299 * red) + (0.587 * green) + (0.114 * blue)
  }

  fileprivate convenience init(ghostty: ghostty_config_color_s) {
    let red = Double(ghostty.r) / 255
    let green = Double(ghostty.g) / 255
    let blue = Double(ghostty.b) / 255
    self.init(red: red, green: green, blue: blue, alpha: 1)
  }
}

extension NSPasteboard.PasteboardType {
  init?(mimeType: String) {
    switch mimeType {
    case "text/plain":
      self = .string
      return
    default:
      break
    }
    guard let utType = UTType(mimeType: mimeType) else {
      self.init(mimeType)
      return
    }
    self.init(utType.identifier)
  }
}

extension NSPasteboard {
  private static let ghosttyEscapeCharacters = "\\ ()[]{}<>\"'`!#$&;|*?\t"

  static func ghosttyEscape(_ str: String) -> String {
    var result = str
    for char in ghosttyEscapeCharacters {
      result = result.replacing(String(char), with: "\\\(char)")
    }
    return result
  }

  static var ghosttySelection: NSPasteboard = {
    NSPasteboard(name: .init("com.mitchellh.ghostty.selection"))
  }()

  func getOpinionatedStringContents() -> String? {
    if let urls = readObjects(forClasses: [NSURL.self]) as? [URL],
      urls.count > 0
    {
      return
        urls
        .map { $0.isFileURL ? Self.ghosttyEscape($0.path) : $0.absoluteString }
        .joined(separator: " ")
    }
    return string(forType: .string)
  }

  static func ghostty(_ clipboard: ghostty_clipboard_e) -> NSPasteboard? {
    switch clipboard {
    case GHOSTTY_CLIPBOARD_STANDARD:
      return Self.general
    case GHOSTTY_CLIPBOARD_SELECTION:
      return Self.ghosttySelection
    default:
      return nil
    }
  }
}
