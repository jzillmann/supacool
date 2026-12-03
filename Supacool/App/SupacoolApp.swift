//
//  SupacoolApp.swift
//  supacool
//
//  Created by khoi on 20/1/26.
//

import AppKit
import ComposableArchitecture
import Foundation
import GhosttyKit
import PostHog
import Sentry
import Sharing
import SwiftUI

private enum GhosttyCLI {
  static let argv: [UnsafeMutablePointer<CChar>?] = {
    @Shared(.settingsFile) var settingsFile
    let overrides = settingsFile.global.shortcutOverrides
    var args: [UnsafeMutablePointer<CChar>?] = []
    let executable = CommandLine.arguments.first ?? "supacool"
    args.append(strdup(executable))
    for keybindArgument in AppShortcuts.ghosttyCLIKeybindArguments(from: overrides) {
      args.append(strdup(keybindArgument))
    }
    args.append(nil)
    return args
  }()
}

@MainActor
final class SupacoolAppDelegate: NSObject, NSApplicationDelegate {
  var appStore: StoreOf<AppFeature>? {
    didSet {
      guard let appStore else { return }
      // Replay any deeplinks that arrived before the store was initialized.
      let buffered = bufferedDeeplinkURLs
      bufferedDeeplinkURLs.removeAll()
      for url in buffered {
        appStore.send(.deeplinkReceived(url))
      }
    }
  }
  var terminalManager: WorktreeTerminalManager?
  private var bufferedDeeplinkURLs: [URL] = []

  func applicationWillTerminate(_ notification: Notification) {
    terminalManager?.saveAllLayoutSnapshots()
    LayoutsKey.flush()
    SettingsFileKey.flush()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // Disable press-and-hold accent menu so that key repeat works in the terminal.
    UserDefaults.standard.register(defaults: [
      "ApplePressAndHoldEnabled": false
    ])
    // Activate on launch so the app lands in front instead of behind whatever
    // terminal launched it (via `make run-app`). Also useful when re-launched
    // from Finder/Dock with no visible windows yet.
    NSApplication.shared.activate(ignoringOtherApps: true)
    appStore?.send(.appLaunched)
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    let app = NSApplication.shared
    guard !app.windows.contains(where: \.isVisible) else { return }
    _ = showMainWindow(from: app)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if flag { return true }
    return showMainWindow(from: sender) ? false : true
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    guard let appStore else {
      SupaLogger("Deeplink").warning("Deeplink received before store initialized, buffering: \(urls)")
      bufferedDeeplinkURLs.append(contentsOf: urls)
      return
    }
    for url in urls {
      appStore.send(.deeplinkReceived(url))
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  private func mainWindow(from sender: NSApplication) -> NSWindow? {
    if let window = sender.windows.first(where: { $0.identifier?.rawValue == WindowID.main }) {
      return window
    }
    if let window = sender.windows.first(where: { $0.identifier?.rawValue != WindowID.settings }) {
      return window
    }
    return sender.windows.first
  }

  private func showMainWindow(from sender: NSApplication) -> Bool {
    guard let window = mainWindow(from: sender) else { return false }
    if window.isMiniaturized {
      window.deminiaturize(nil)
    }
    sender.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    return true
  }
}

@main
@MainActor
struct SupacoolApp: App {
  @NSApplicationDelegateAdaptor(SupacoolAppDelegate.self) private var appDelegate
  @State private var ghostty: GhosttyRuntime
  @State private var ghosttyShortcuts: GhosttyShortcutManager
  @State private var terminalManager: WorktreeTerminalManager
  @State private var commandKeyObserver: CommandKeyObserver
  @State private var store: StoreOf<AppFeature>
  /// Supacool: remote-control plane — embedded MCP server exposing read-only
  /// board tools on localhost. Listening is gated by the remote-control
  /// settings toggle; the instance lives for the whole app run.
  @State private var mcpControlServer: MCPControlServer
  /// Supacool: routes dropped screenshots through `ImageTransportClient`
  /// (local copy vs. scp-to-remote) so remote terminals get an uploaded
  /// path the agent can read instead of a meaningless Mac-side path.
  @State private var imageDropCoordinator: ImageDropCoordinator

  @MainActor init() {
    // Ignore SIGPIPE process-wide. The app writes into child-process pipes
    // and PTYs all over (lifecycle scripts, owned-process teardown, the hook
    // socket, ghostty surfaces); a write after the reader died delivers
    // SIGPIPE, whose default action silently kills the whole app — no crash
    // report, the board just vanishes (exited due to SIGPIPE, 2026-08-25,
    // mid session-removal while its worktree's processes were being
    // SIGTERMed). Ignored, those writes fail with EPIPE instead, which every
    // caller already treats as an ordinary error.
    signal(SIGPIPE, SIG_IGN)
    // Refuse to start a second non-isolated instance against the same
    // ~/.supacool — two instances racing the shared board files silently
    // corrupt state (open sessions vanish). Must run before the @Shared
    // board access below. Isolated previews redirect $HOME, so they lock a
    // different file and are never blocked.
    // Skipped under a test host (the runner launches the app as its host
    // process; enforcing the guard there would quit it and hang the runner).
    if !SingleInstanceGuard.isRunningInTests, !SingleInstanceGuard.acquire() {
      SingleInstanceGuard.presentAlreadyRunningAndExit()
    }
    NSWindow.allowsAutomaticWindowTabbing = false
    UserDefaults.standard.set(200, forKey: "NSInitialToolTipDelay")
    @Shared(.settingsFile) var settingsFile
    let initialSettings = settingsFile.global
    Self.bootstrapObservability(settings: initialSettings)
    if let resourceURL = Bundle.main.resourceURL?.appendingPathComponent("ghostty") {
      setenv("GHOSTTY_RESOURCES_DIR", resourceURL.path, 1)
    }
    TerminfoInstaller.installIfNeeded()
    GhosttyCLI.argv.withUnsafeBufferPointer { buffer in
      let argc = UInt(max(0, buffer.count - 1))
      let argv = UnsafeMutablePointer(mutating: buffer.baseAddress)
      if ghostty_init(argc, argv) != GHOSTTY_SUCCESS {
        preconditionFailure("ghostty_init failed")
      }
    }
    let runtime = GhosttyRuntime()
    _ghostty = State(initialValue: runtime)
    let shortcuts = GhosttyShortcutManager(runtime: runtime)
    _ghosttyShortcuts = State(initialValue: shortcuts)
    let terminalManager = WorktreeTerminalManager(
      runtime: runtime,
      ownedProcessTracker: WorktreeOwnedProcessTracker()
    )
    Self.configureLayoutPersistence(for: terminalManager)
    _terminalManager = State(initialValue: terminalManager)
    let keyObserver = CommandKeyObserver()
    _commandKeyObserver = State(initialValue: keyObserver)
    let appStore = Store(
      initialState: AppFeature.State(settings: SettingsFeature.State(settings: initialSettings))
    ) {
      AppFeature()
        .logActions()
    } withDependencies: { values in
      values.terminalClient = TerminalClient(
        send: { command in
          terminalManager.handleCommand(command)
        },
        events: {
          terminalManager.eventStream()
        },
        tabExists: { worktreeID, tabID in
          terminalManager.tabExists(worktreeID: worktreeID, tabID: tabID)
        },
        surfaceExists: { worktreeID, tabID, surfaceID in
          terminalManager.surfaceExists(worktreeID: worktreeID, tabID: tabID, surfaceID: surfaceID)
        },
        readPrimarySurfaceContents: { worktreeID, tabID in
          terminalManager.readPrimarySurfaceContents(worktreeID: worktreeID, tabID: tabID)
        },
        hookSocketPath: { terminalManager.socketServer?.socketPath },
        addSessionShellTerminal: { sessionID, worktree in
          terminalManager.addShellTerminal(toSession: sessionID, in: worktree)
        },
        removeAuxiliaryTerminal: { sessionID, terminalID, worktree in
          terminalManager.removeAuxiliaryTerminal(
            sessionID: sessionID, terminalID: terminalID, in: worktree)
        },
        convertTerminalToSplit: { sessionID, terminalID, worktree in
          terminalManager.convertTerminalToSplit(
            sessionID: sessionID, terminalID: terminalID, in: worktree)
        },
        convertPaneToTab: { sessionID, paneID, worktree in
          terminalManager.convertPaneToTab(
            sessionID: sessionID, paneID: paneID, in: worktree)
        },
        pruneLayoutsForRemovedSession: { sessionID, worktreeID in
          terminalManager.pruneLayoutsForRemovedSession(
            sessionID: sessionID, worktreeID: worktreeID)
        }
      )
      // Supacool's Matrix Board replaced supacode's sidebar with PR Pulse,
      // per-session PR Refresher, and RepoStatusChip, and RepositoriesFeature
      // holds only each repo's main worktree (which board PR matching ignores).
      // Running WorktreeInfoWatcherManager in production only burned 30–60s
      // `git diff` + `gh api graphql` loops whose output the board never reads
      // and invalidated ContentView/FullScreenTerminalView on every tick.
      values.worktreeInfoWatcher = WorktreeInfoWatcherClient(
        send: { _ in },
        events: { AsyncStream { $0.finish() } }
      )
    }
    _store = State(initialValue: appStore)
    let mcpControlServer = MCPControlServer(store: appStore, terminalManager: terminalManager)
    mcpControlServer.startFollowingSettings()
    _mcpControlServer = State(initialValue: mcpControlServer)

    // Supacool: install the image-drop coordinator BEFORE touching
    // `appDelegate` so every stored-property init is satisfied.
    // One static handler on GhosttySurfaceView routes dropped
    // screenshots through ImageTransportClient — local sessions copy
    // to $TMPDIR, remote sessions scp over the ssh spawn flow's
    // ControlMaster.
    let imageDropCoordinator = ImageDropCoordinator(transport: .liveValue)
    _imageDropCoordinator = State(initialValue: imageDropCoordinator)
    GhosttySurfaceView.imageDropHandler = { @Sendable url, surfaceID in
      await imageDropCoordinator.handleDrop(url: url, surfaceID: surfaceID)
    }

    appDelegate.appStore = appStore
    appDelegate.terminalManager = terminalManager
  }

  /// Production-only crash-reporting + analytics bootstrap. Extracted from
  /// `init` to keep the initializer under SwiftLint's body-length limit;
  /// compiled out entirely in DEBUG.
  @MainActor private static func bootstrapObservability(settings: GlobalSettings) {
    #if !DEBUG
      let sentryDSN = "__SENTRY_DSN__"
      if settings.crashReportsEnabled, !sentryDSN.hasPrefix("__") {
        SentrySDK.start { options in
          options.dsn = sentryDSN
          options.tracesSampleRate = 0.0
          options.enableAppHangTracking = false
        }
      }
      let posthogAPIKey = "__POSTHOG_API_KEY__"
      let posthogHost = "__POSTHOG_HOST__"
      if settings.analyticsEnabled, !posthogAPIKey.hasPrefix("__"), !posthogHost.hasPrefix("__") {
        let config = PostHogConfig(apiKey: posthogAPIKey, host: posthogHost)
        config.enableSwizzling = false
        PostHogSDK.shared.setup(config)
        if let hardwareUUID = HardwareInfo.uuid {
          PostHogSDK.shared.identify(hardwareUUID)
        }
      }
    #endif
  }

  private static func configureLayoutPersistence(for terminalManager: WorktreeTerminalManager) {
    // Always persist layouts regardless of `restoreTerminalLayoutEnabled`, so enabling
    // the setting retroactively restores the most recent session.
    terminalManager.saveLayoutSnapshot = { worktreeID, snapshot in
      @Shared(.layouts) var layouts: [String: TerminalLayoutSnapshot] = [:]
      guard layouts[worktreeID] != snapshot else { return }
      $layouts.withLock { dict in
        if let snapshot {
          dict[worktreeID] = snapshot
        } else {
          dict.removeValue(forKey: worktreeID)
        }
      }
    }
    terminalManager.saveLayoutSnapshotsBatch = { batch in
      @Shared(.layouts) var layouts: [String: TerminalLayoutSnapshot] = [:]
      let hasChange = batch.contains { worktreeID, snapshot in
        layouts[worktreeID] != snapshot
      }
      guard hasChange else { return }
      $layouts.withLock { dict in
        for (worktreeID, snapshot) in batch {
          if let snapshot {
            dict[worktreeID] = snapshot
          } else {
            dict.removeValue(forKey: worktreeID)
          }
        }
      }
    }
    let loadSavedLayoutSnapshot: (Worktree.ID) -> TerminalLayoutSnapshot? = { worktreeID in
      @SharedReader(.layouts) var layouts: [String: TerminalLayoutSnapshot] = [:]
      return layouts[worktreeID]
    }
    terminalManager.loadSavedLayoutSnapshot = loadSavedLayoutSnapshot
    terminalManager.loadLayoutSnapshot = { worktreeID in
      @SharedReader(.settingsFile) var settingsFile
      guard settingsFile.global.restoreTerminalLayoutEnabled else { return nil }
      return loadSavedLayoutSnapshot(worktreeID)
    }
  }

  var body: some Scene {
    Window("Supacool", id: WindowID.main) {
      FixedMinimumSizeLayout(minimumSize: CGSize(width: 640, height: 420)) {
        GhosttyColorSchemeSyncView(ghostty: ghostty) {
          ContentView(store: store, terminalManager: terminalManager)
            .environment(ghosttyShortcuts)
            .environment(commandKeyObserver)
            .environment(\.openURL, .preferredBrowser)
        }
        .openSettingsOnSelection(store: store)
        .openDeeplinkCheatsheetOnRequest(store: store)
      }
    }
    .handlesExternalEvents(matching: [])
    .environment(ghosttyShortcuts)
    .environment(commandKeyObserver)
    .commands {
      WorktreeCommands(store: store)
      // Supacool: SidebarCommands dropped — the sidebar-toggle / reveal-in-sidebar
      // commands don't make sense without a sidebar. Menu stays cleaner.
      TerminalCommands(ghosttyShortcuts: ghosttyShortcuts)
      WindowCommands()
      CommandGroup(after: .textEditing) {
        let cmdPalette = AppShortcuts.commandPalette.effective(from: store.settings.shortcutOverrides)
        Button("Command Palette") {
          store.send(.commandPalette(.togglePresented))
        }
        .appKeyboardShortcut(cmdPalette)
        .help("Command Palette (\(cmdPalette?.display ?? "none"))")
      }
      UpdateCommands(store: store.scope(state: \.updates, action: \.updates))
      Group {
        CommandGroup(replacing: .windowList) {}
        CommandGroup(replacing: .singleWindowList) {
          Button("Supacool") {
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == WindowID.main }) {
              window.makeKeyAndOrderFront(nil)
              NSApp.activate(ignoringOtherApps: true)
            }
          }
          .keyboardShortcut("0")
          .help("Show main window (⌘0)")
        }
      }
      CommandGroup(replacing: .appSettings) {
        SettingsMenuButton(shortcutOverrides: store.settings.shortcutOverrides) {
          store.send(.settings(.setSelection(.general)))
        }
      }
      CommandGroup(replacing: .help) {
        DeeplinkCheatsheetMenuButton()
        Divider()
        Button("Submit GitHub Issue") {
          guard let url = URL(string: "https://github.com/jzillmann/supacool/issues/new") else { return }
          WebBrowser.open(url)
        }
        .help("Submit GitHub Issue")
      }
      CommandGroup(replacing: .appTermination) {
        Button("Quit Supacool") {
          store.send(.requestQuit)
        }
        .keyboardShortcut("q")
        .help("Quit Supacool (⌘Q)")
      }
    }
    Window("Settings", id: WindowID.settings) {
      SettingsView(store: store)
        .environment(ghosttyShortcuts)
        .environment(commandKeyObserver)
        .environment(mcpControlServer)
        .environment(\.openURL, .preferredBrowser)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbarColorScheme(store.settings.appearanceMode.colorScheme, for: .windowToolbar)
    }
    .handlesExternalEvents(matching: [])
    .windowToolbarStyle(.unified)
    .defaultSize(width: 800, height: 600)
    .restorationBehavior(.disabled)
    Window("Deeplink Reference", id: WindowID.deeplinkCheatsheet) {
      DeeplinkCheatsheetView()
    }
    .handlesExternalEvents(matching: [])
    .windowToolbarStyle(.unified)
    .defaultSize(width: 720, height: 640)
    .restorationBehavior(.disabled)
  }
}
