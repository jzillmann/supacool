import AppKit
import ComposableArchitecture
import Foundation
import PostHog
import SwiftUI

private nonisolated let deeplinkLogger = SupaLogger("Deeplink")

private enum CancelID {
  static let periodicRefresh = "app.periodicRefresh"
}

@Reducer
struct AppFeature {
  @ObservableState
  struct State: Equatable {
    var repositories: RepositoriesFeature.State
    var settings: SettingsFeature.State
    var updates = UpdatesFeature.State()
    var commandPalette = CommandPaletteFeature.State()
    var board = BoardFeature.State()
    var openActionSelection: OpenWorktreeAction = .finder
    var selectedRunScript: String = ""
    var runScriptDraft: String = ""
    var isRunScriptPromptPresented = false
    var notificationIndicatorCount: Int = 0
    var lastKnownSystemNotificationsEnabled: Bool
    var scenePhase: ScenePhase = .active
    var pendingDeeplinks: [Deeplink] = []
    var isDeeplinkCheatsheetRequested = false
    @Presents var alert: AlertState<Alert>?
    @Presents var deeplinkInputConfirmation: DeeplinkInputConfirmationFeature.State?

    init(
      repositories: RepositoriesFeature.State = .init(),
      settings: SettingsFeature.State = .init()
    ) {
      self.repositories = repositories
      self.settings = settings
      lastKnownSystemNotificationsEnabled = settings.systemNotificationsEnabled
    }
  }

  enum Action {
    case appLaunched
    case scenePhaseChanged(ScenePhase)
    case repositories(RepositoriesFeature.Action)
    case settings(SettingsFeature.Action)
    case updates(UpdatesFeature.Action)
    case commandPalette(CommandPaletteFeature.Action)
    case board(BoardFeature.Action)
    case openActionSelectionChanged(OpenWorktreeAction)
    case worktreeSettingsLoaded(RepositorySettings, worktreeID: Worktree.ID)
    case openSelectedWorktree
    case openWorktree(OpenWorktreeAction)
    case openWorktreeFailed(OpenActionError)
    case requestQuit
    case newTerminal
    case runScript
    case runScriptDraftChanged(String)
    case runScriptPromptPresented(Bool)
    case saveRunScriptAndRun
    case stopRunScript
    case closeTab
    case closeSurface
    case startSearch
    case searchSelection
    case navigateSearchNext
    case navigateSearchPrevious
    case endSearch
    case systemNotificationsPermissionFailed(errorMessage: String?)
    case notificationSessionClicked(AgentSession.ID)
    case deeplinkReceived(URL)
    case deeplink(Deeplink)
    case deeplinkCheatsheetOpened
    case alert(PresentationAction<Alert>)
    case deeplinkInputConfirmation(PresentationAction<DeeplinkInputConfirmationFeature.Action>)
    case terminalEvent(TerminalClient.Event)
  }

  enum Alert: Equatable {
    case dismiss
    case confirmQuit
  }

  @Dependency(AnalyticsClient.self) private var analyticsClient
  @Dependency(DeeplinkClient.self) private var deeplinkClient
  @Dependency(RepositoryPersistenceClient.self) private var repositoryPersistence
  @Dependency(WorkspaceClient.self) private var workspaceClient
  @Dependency(NotificationSoundClient.self) private var notificationSoundClient
  @Dependency(SystemNotificationClient.self) private var systemNotificationClient
  @Dependency(TerminalClient.self) private var terminalClient
  @Dependency(WorktreeInfoWatcherClient.self) private var worktreeInfoWatcher
  @Dependency(ClaudeSettingsClient.self) private var claudeSettingsClient
  @Dependency(CodexSettingsClient.self) private var codexSettingsClient
  @Dependency(PiSettingsClient.self) private var piSettingsClient
  @Dependency(\.uuid) private var uuid

  var body: some Reducer<State, Action> {
    let core = Reduce<State, Action> { state, action in
      switch action {
      case .appLaunched:
        return .merge(
          .send(.repositories(.task)),
          .send(.settings(.task)),
          .run { _ in
            await MainActor.run {
              NSApplication.shared.dockTile.badgeLabel = nil
            }
          },
          .run { send in
            for await event in await terminalClient.events() {
              await send(.terminalEvent(event))
            }
          },
          .run { send in
            for await event in await worktreeInfoWatcher.events() {
              await send(.repositories(.worktreeInfoEvent(event)))
            }
          },
          .run { send in
            for await sessionID in await systemNotificationClient.sessionClicks() {
              await send(.notificationSessionClicked(sessionID))
            }
          },
          checkStaleHooksEffect(),
          evaluateGettingStartedEffect(state: state),
          // Permanent-delete any trashed sessions past their 3-day
          // retention window. Routes back through `deleteFromTrash` →
          // `.delegate(.sessionRemoved)` so the same git cleanup path
          // runs as for an explicit "Delete now" tap.
          .send(.board(._sweepExpiredTrash)),
          .send(.board(._sweepStaleTranscripts))
        )

      case .scenePhaseChanged(let phase):
        state.scenePhase = phase
        state.board.isAppActive = (phase == .active)
        switch phase {
        case .active:
          analyticsClient.capture("app_activated", nil)
          return .merge(
            .send(.repositories(.refreshWorktrees)),
            // Re-check Getting Started predicates on every activation —
            // covers the "user added a remote host in Settings and came
            // back" path without coupling to RemoteHostsFeature.
            evaluateGettingStartedEffect(state: state),
            .run { send in
              while !Task.isCancelled {
                try? await ContinuousClock().sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                await send(.repositories(.refreshWorktrees))
              }
            }
            .cancellable(id: CancelID.periodicRefresh, cancelInFlight: true)
          )
        case .inactive, .background:
          return .cancel(id: CancelID.periodicRefresh)
        @unknown default:
          return .cancel(id: CancelID.periodicRefresh)
        }

      case .repositories(.delegate(.selectedWorktreeChanged(let worktree))):
        let lastFocusedWorktreeID = worktree?.id
        let repositoryPersistence = repositoryPersistence
        guard let worktree else {
          state.openActionSelection = .finder
          state.selectedRunScript = ""
          state.runScriptDraft = ""
          state.isRunScriptPromptPresented = false
          var effects: [Effect<Action>] = [
            .run { _ in
              await terminalClient.send(.setSelectedWorktreeID(nil))
            },
            .run { _ in
              await worktreeInfoWatcher.send(.setSelectedWorktreeID(nil))
            },
          ]
          if !state.repositories.isShowingArchivedWorktrees {
            effects.insert(
              .run { _ in
                await repositoryPersistence.saveLastFocusedWorktreeID(lastFocusedWorktreeID)
              },
              at: 0
            )
          }
          return .merge(effects)
        }
        let rootURL = worktree.repositoryRootURL
        let worktreeID = worktree.id
        state.runScriptDraft = ""
        state.isRunScriptPromptPresented = false
        @Shared(.repositorySettings(rootURL)) var repositorySettings
        let settings = repositorySettings
        return .merge(
          .run { _ in
            await repositoryPersistence.saveLastFocusedWorktreeID(lastFocusedWorktreeID)
          },
          .run { _ in
            await terminalClient.send(.setSelectedWorktreeID(worktree.id))
          },
          .run { _ in
            await worktreeInfoWatcher.send(.setSelectedWorktreeID(worktree.id))
          },
          .send(.worktreeSettingsLoaded(settings, worktreeID: worktreeID))
        )

      case .repositories(.delegate(.worktreeCreated(let worktree))):
        let shouldRunSetupScript =
          state.repositories.pendingSetupScriptWorktreeIDs.contains(worktree.id)
        return .run { _ in
          await terminalClient.send(
            .ensureInitialTab(
              worktree,
              runSetupScriptIfNew: shouldRunSetupScript,
              focusing: false
            )
          )
        }

      case .repositories(.delegate(.repositoriesChanged(let repositories))):
        let archivedIDs = state.repositories.archivedWorktreeIDSet
        let deleteScriptIDs = state.repositories.deleteScriptWorktreeIDs
        // Supacool: `Repository.worktrees` only carries the repo-root entry
        // (mainOnly filter), so worktree-backed and remote agent sessions
        // are invisible here. Union the live session worktreeIDs into the
        // keep set so adding a repo doesn't wipe their terminal state.
        let sessionWorktreeIDs = Set(state.board.sessions.map(\.worktreeID))
        let ids = Set(
          repositories.flatMap { $0.worktrees.map(\.id) }
            .filter { !archivedIDs.contains($0) || deleteScriptIDs.contains($0) }
        ).union(sessionWorktreeIDs)
        state.repositories.runScriptWorktreeIDs.formIntersection(ids)
        let recencyIDs = CommandPaletteFeature.recencyRetentionIDs(
          from: repositories,
          sessions: state.board.sessions
        )
        let worktrees = state.repositories.worktreesForInfoWatcher()
        var effects: [Effect<Action>] = [
          // Live-refresh the New Terminal sheet's repo picker if it's open.
          // Without this, the picker freezes on whatever snapshot the
          // sheet was opened with — invisible to the user since they
          // assume "I added a repo, why isn't it here?" is a UI bug.
          .send(.board(._repositoriesUpdated(repositories: Array(state.repositories.orderedRepositories)))),
          .send(.commandPalette(.pruneRecency(recencyIDs))),
          .run { _ in
            await terminalClient.send(.prune(ids))
          },
          .run { _ in
            await worktreeInfoWatcher.send(.setWorktrees(worktrees))
          },
        ]
        if case .repository(let repositoryID)? = state.settings.selection,
          !repositories.contains(where: { $0.id == repositoryID })
        {
          effects.append(.send(.settings(.setSelection(.general))))
        }
        if !state.pendingDeeplinks.isEmpty {
          let pending = state.pendingDeeplinks
          state.pendingDeeplinks.removeAll()
          for deeplink in pending {
            effects.append(.send(.deeplink(deeplink)))
          }
        }
        // Re-check the Getting Started carousel: if the user just added a
        // repo, the "Setup repo" card needs to disappear.
        effects.append(evaluateGettingStartedEffect(state: state))
        return .merge(effects)

      case .repositories(.delegate(.openRepositorySettings(let repositoryID))):
        guard state.repositories.repositories.contains(where: { $0.id == repositoryID }) else {
          return .none
        }
        return .send(.settings(.setSelection(.repository(repositoryID))))

      case .repositories(.delegate(.runBlockingScript(let worktree, _, let kind, let script))):
        return .run { _ in
          await terminalClient.send(.runBlockingScript(worktree, kind: kind, script: script))
        }

      case .repositories(.delegate(.selectTerminalTab(let worktreeID, let repositoryID, let kind, let tabId))):
        // Never gate on `worktree(for:)` — Supacool's repository load keeps
        // only the main worktree in state, so that lookup misses for every
        // board session and this used to silently return `.none` (the
        // "View Terminal" button did nothing). A shim carries everything
        // both the terminal manager and the board need.
        let scriptWorktree = resolveBoardSessionWorktree(
          repositoryID: repositoryID ?? worktreeID,
          worktreeID: worktreeID,
          state: state.repositories
        )
        return .merge(
          .send(
            .board(
              .scriptTerminalRequested(
                ScriptTerminalPresentation(
                  worktree: scriptWorktree,
                  tabID: tabId,
                  title: kind.tabTitle
                )
              )
            )
          ),
          .run { [scriptWorktree] _ in
            await terminalClient.send(.selectTab(scriptWorktree, tabID: tabId))
          }
        )

      case .repositories(.delegate(.worktreeDeleteFailed(let worktreeID, let message))):
        // Surface the failure to the user — RepositoriesFeature also
        // sets `state.alert`, but that alert renders in the dead
        // sidebar UI which Supacool doesn't show. The tray card is the
        // only place a Matrix Board user will actually notice this.
        // Also drop the in-flight `.worktreeDeleting` card so the
        // failure replaces it (mirrors `.sessionCreating` →
        // `.sessionSpawnFailed`).
        let card = TrayCard(kind: .worktreeDeleteFailed(path: worktreeID, message: message))
        return .merge(
          .send(.board(.trayNoteWorktreeDeleteResolved(worktreeID: worktreeID))),
          .send(.board(.trayCardPushed(card)))
        )

      case .repositories(.delegate(.worktreeDeleteStarted(let worktreeID, let displayName))):
        // Push an in-progress tray card mirroring `.sessionCreating`.
        // The card is auto-dismissed by `.worktreeDeleteSucceeded` or
        // replaced by the failure card via `.worktreeDeleteFailed`.
        let card = TrayCard(
          kind: .worktreeDeleting(worktreeID: worktreeID, displayName: displayName)
        )
        return .send(.board(.trayCardPushed(card)))

      case .repositories(.delegate(.worktreeDeleteSucceeded(let worktreeID))):
        return .send(.board(.trayNoteWorktreeDeleteResolved(worktreeID: worktreeID)))

      case .board(.delegate(.prioritySessionTerminated(let sessionID, let title, let body))):
        guard state.scenePhase != .active, state.settings.systemNotificationsEnabled else {
          return .none
        }
        return .run { _ in
          await systemNotificationClient.send(title, body, sessionID)
        }

      // Unlike a priority termination, fire even when the app is foreground:
      // the user is often heads-down in another session's terminal, and the
      // whole point is to pull attention to a PR that just needs them.
      case .board(.delegate(.pullRequestReturnedToCourt(let sessionID, let title, let body))):
        guard state.settings.systemNotificationsEnabled else { return .none }
        return .run { _ in
          await systemNotificationClient.send(title, body, sessionID)
        }

      // Foreground too, same reasoning: the stray session is usually one the
      // user is typing into right now, so the warning must reach them there.
      case .board(.delegate(.pullRequestPickedUpByWatcher(let sessionID, let title, let body))):
        guard state.settings.systemNotificationsEnabled else { return .none }
        return .run { _ in
          await systemNotificationClient.send(title, body, sessionID)
        }

      case .notificationSessionClicked(let sessionID):
        // Deep-link a notification click to the session's full-screen
        // terminal. The session may be gone by click time (trashed, removed);
        // the UN delegate has already raised the main window, so just stop.
        guard state.board.sessions.contains(where: { $0.id == sessionID }) else { return .none }
        return .send(.board(.focusSession(id: sessionID)))

      case .board(.delegate(.openSettingsRequested(let section))):
        return .send(.settings(.setSelection(section)))

      case .board(.delegate(.reinstallHooksRequested(let slots))):
        return .run { send in
          for slot in slots {
            await send(.settings(.agentHookInstallTapped(slot)))
          }
        }

      case .board(.delegate(.gettingStartedSetupRequested(let task))):
        // `.settings(.setSelection(...))` on its own is enough to pop the
        // settings window open — `OpenSettingsOnSelection` (see
        // SettingsOpenBridge.swift) watches the selection and triggers
        // `openWindow(id: WindowID.settings)` for us.
        switch task {
        case .setupRepo:
          return .send(.repositories(.setOpenPanelPresented(true)))
        case .installHooks:
          return .send(.settings(.setSelection(.codingAgents)))
        case .setupRemoteHost:
          return .send(.settings(.setSelection(.remoteHosts)))
        }

      case .board(.delegate(.gettingStartedReevaluateRequested)):
        return evaluateGettingStartedEffect(state: state)

      case .board(.delegate(.newTerminalRequested(let fromSessionID))):
        let repositories = Array(state.repositories.orderedRepositories)
        if let fromSessionID {
          return .send(
            .board(.openNewTerminalSheetFromSession(id: fromSessionID, repositories: repositories))
          )
        }
        return .send(.board(.openNewTerminalSheet(repositories: repositories)))

      case .board(.delegate(.refreshWorktreeRequested(let worktreeID))):
        // Replay the same watcher events that normally drive branch,
        // dirty count, ahead/behind, and PR state. The explicit PR event
        // matters when the user refreshes/clicks an already-selected
        // panel — the watcher selection path intentionally coalesces
        // duplicate selections, so it will not emit on its own.
        var effects: [Effect<Action>] = [
          .send(
            .repositories(
              .worktreeInfoEvent(.branchChanged(worktreeID: worktreeID))
            )
          ),
          .send(
            .repositories(
              .worktreeInfoEvent(.filesChanged(worktreeID: worktreeID))
            )
          ),
        ]
        if let repositoryID = state.repositories.repositoryID(containing: worktreeID),
          let repository = state.repositories.repositories[id: repositoryID]
        {
          effects.append(
            .send(
              .repositories(
                .worktreeInfoEvent(
                  .repositoryPullRequestRefresh(
                    repositoryRootURL: repository.rootURL,
                    worktreeIDs: repository.worktrees.map(\.id)
                  )
                )
              )
            )
          )
        }
        return .merge(effects)

      case .settings(.delegate(.hookInstallSucceeded(let slot))):
        return .merge(
          .send(.board(.trayNoteHookInstalled(slot: slot))),
          evaluateGettingStartedEffect(state: state)
        )

      case .settings(.delegate(.hookInstallFailed(let slot, let message))):
        let card = TrayCard(
          kind: .hookInstallFailed(slot: slot, message: message)
        )
        return .send(.board(.trayCardPushed(card)))

      case .board(
        .delegate(
          .sessionRemoved(
            let sessionID,
            let repositoryID,
            let worktreeID,
            let deleteBackingWorktree,
            let additionalWorktreeIDsToDelete
          )
        )
      ):
        // Always attempt destroyTab, even when the live `Worktree`
        // record can't be resolved — the terminal manager keys its
        // state by `worktree.id`, so a shim is enough. Gating this
        // lookup used to leak the PTY (and the agent process inside)
        // whenever a session was removed after its repo went away.
        let worktree = resolveBoardSessionWorktree(
          repositoryID: repositoryID,
          worktreeID: worktreeID,
          state: state.repositories
        )
        return .run { send in
          await terminalClient.send(.destroyTab(worktree, tabID: TerminalTabID(rawValue: sessionID)))
          if deleteBackingWorktree {
            await send(.repositories(.deleteWorktreeConfirmed(worktreeID, repositoryID)))
          }
          // Clean up any worktrees the session created over its lifetime
          // that aren't the state-key worktree (today: the convert-to-
          // worktree popover creates these). No tab destruction needed —
          // no surface state was ever anchored under these paths.
          for extraID in additionalWorktreeIDsToDelete {
            await send(.repositories(.deleteWorktreeConfirmed(extraID, repositoryID)))
          }
        }

      case .settings(.setSelection(let selection)):
        let resolvedSelection = selection ?? .general
        switch resolvedSelection {
        case .repository(let repositoryID):
          guard let repository = state.repositories.repositories[id: repositoryID] else {
            state.settings.repositorySettings = nil
            return .none
          }
          @Shared(.repositorySettings(repository.rootURL)) var repositorySettings
          var repoSettingsState = RepositorySettingsFeature.State(
            rootURL: repository.rootURL,
            settings: repositorySettings
          )
          repoSettingsState.globalCopyIgnoredOnWorktreeCreate =
            state.settings.copyIgnoredOnWorktreeCreate
          repoSettingsState.globalCopyUntrackedOnWorktreeCreate =
            state.settings.copyUntrackedOnWorktreeCreate
          repoSettingsState.globalPullRequestMergeStrategy =
            state.settings.pullRequestMergeStrategy
          state.settings.repositorySettings = repoSettingsState
        case .general, .notifications, .worktree, .codingAgents, .shortcuts, .updates, .github,
          .linear, .remoteHosts, .remoteControl:
          state.settings.repositorySettings = nil
        }
        return .none

      case .settings(.delegate(.settingsChanged(let settings))):
        let shouldCheckSystemNotificationPermission =
          settings.systemNotificationsEnabled && !state.lastKnownSystemNotificationsEnabled
        state.lastKnownSystemNotificationsEnabled = settings.systemNotificationsEnabled
        if let selectedWorktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) {
          let rootURL = selectedWorktree.repositoryRootURL
          @Shared(.repositorySettings(rootURL)) var repositorySettings
          state.openActionSelection = OpenWorktreeAction.fromSettingsID(
            repositorySettings.openActionID,
            defaultEditorID: settings.defaultEditorID
          )
        }
        return .merge(
          .send(.repositories(.setGithubIntegrationEnabled(settings.githubIntegrationEnabled))),
          .send(
            .repositories(
              .setMergedWorktreeAction(
                settings.mergedWorktreeAction
              )
            )
          ),
          .send(
            .repositories(
              .setMoveNotifiedWorktreeToTop(
                settings.moveNotifiedWorktreeToTop
              )
            )
          ),
          .send(
            .repositories(
              .setAutoDeleteArchivedWorktreesAfterDays(
                settings.autoDeleteArchivedWorktreesAfterDays
              )
            )
          ),
          .send(
            .updates(
              .applySettings(
                updateChannel: settings.updateChannel,
                automaticallyChecks: settings.updatesAutomaticallyCheckForUpdates,
                automaticallyDownloads: settings.updatesAutomaticallyDownloadUpdates
              )
            )
          ),
          .run { _ in
            await terminalClient.send(.setNotificationsEnabled(settings.inAppNotificationsEnabled))
          },
          .run { _ in
            await terminalClient.send(.refreshTabBarVisibility)
          },
          .run { _ in
            await worktreeInfoWatcher.send(
              .setPullRequestTrackingEnabled(settings.githubIntegrationEnabled)
            )
          },
          .run { send in
            guard shouldCheckSystemNotificationPermission else { return }
            let status = await systemNotificationClient.authorizationStatus()
            switch status {
            case .authorized:
              return
            case .notDetermined:
              let result = await systemNotificationClient.requestAuthorization()
              if !result.granted {
                await send(
                  .systemNotificationsPermissionFailed(errorMessage: result.errorMessage)
                )
              }
            case .denied:
              await send(.systemNotificationsPermissionFailed(errorMessage: "Authorization status is denied."))
            }
          }
        )

      case .openActionSelectionChanged(let action):
        state.openActionSelection = action
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        let rootURL = worktree.repositoryRootURL
        let actionID = action.settingsID
        @Shared(.repositorySettings(rootURL)) var repositorySettings
        $repositorySettings.withLock { $0.openActionID = actionID }
        return .none

      case .openSelectedWorktree:
        return .send(.openWorktree(OpenWorktreeAction.availableSelection(state.openActionSelection)))

      case .openWorktree(let action):
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        analyticsClient.capture("worktree_opened", ["action": action.settingsID])
        if action == .editor {
          let shouldRunSetupScript =
            state.repositories.pendingSetupScriptWorktreeIDs.contains(worktree.id)
          return .run { _ in
            await terminalClient.send(
              .createTabWithInput(
                worktree,
                input: "$EDITOR",
                runSetupScriptIfNew: shouldRunSetupScript
              )
            )
          }
        }
        return .run { send in
          await workspaceClient.open(action, worktree) { error in
            send(.openWorktreeFailed(error))
          }
        }

      case .openWorktreeFailed(let error):
        state.alert = AlertState {
          TextState(error.title)
        } actions: {
          ButtonState(role: .cancel, action: .dismiss) {
            TextState("OK")
          }
        } message: {
          TextState(error.message)
        }
        return .none

      case .requestQuit:
        #if !DEBUG
          guard state.settings.confirmBeforeQuit else {
            analyticsClient.capture("app_quit", nil)
            return .run { @MainActor _ in
              NSApplication.shared.terminate(nil)
            }
          }
          state.alert = AlertState {
            TextState("Quit Supacool?")
          } actions: {
            ButtonState(action: .confirmQuit) {
              TextState("Quit")
            }
            ButtonState(role: .cancel, action: .dismiss) {
              TextState("Cancel")
            }
          } message: {
            TextState("This will close all terminal sessions.")
          }
          return .none
        #else
          return .run { @MainActor _ in
            NSApplication.shared.terminate(nil)
          }
        #endif

      case .newTerminal:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        analyticsClient.capture("terminal_tab_created", nil)
        let shouldRunSetupScript = state.repositories.pendingSetupScriptWorktreeIDs.contains(worktree.id)
        return .run { _ in
          await terminalClient.send(.createTab(worktree, runSetupScriptIfNew: shouldRunSetupScript))
        }

      case .runScript:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        let trimmed = state.selectedRunScript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          if state.isRunScriptPromptPresented {
            return .none
          }
          state.runScriptDraft = state.selectedRunScript
          state.isRunScriptPromptPresented = true
          return .none
        }
        analyticsClient.capture("script_run", nil)
        state.repositories.runScriptWorktreeIDs.insert(worktree.id)
        let script = state.selectedRunScript
        return .run { _ in
          await terminalClient.send(.runBlockingScript(worktree, kind: .run, script: script))
        }

      case .runScriptDraftChanged(let script):
        state.runScriptDraft = script
        return .none

      case .runScriptPromptPresented(let isPresented):
        state.isRunScriptPromptPresented = isPresented
        if !isPresented {
          state.runScriptDraft = ""
        }
        return .none

      case .saveRunScriptAndRun:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          state.isRunScriptPromptPresented = false
          state.runScriptDraft = ""
          return .none
        }
        let script = state.runScriptDraft
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          return .none
        }
        let rootURL = worktree.repositoryRootURL
        @Shared(.repositorySettings(rootURL)) var repositorySettings
        $repositorySettings.withLock { $0.runScript = script }
        if state.settings.repositorySettings?.rootURL == rootURL {
          state.settings.repositorySettings?.settings.runScript = script
        }
        state.selectedRunScript = script
        state.isRunScriptPromptPresented = false
        state.runScriptDraft = ""
        return .send(.runScript)

      case .stopRunScript:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.stopRunScript(worktree))
        }

      case .closeTab:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        analyticsClient.capture("terminal_tab_closed", nil)
        return .run { _ in
          await terminalClient.send(.closeFocusedTab(worktree))
        }

      case .closeSurface:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.closeFocusedSurface(worktree))
        }

      case .startSearch:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.startSearch(worktree))
        }

      case .searchSelection:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.searchSelection(worktree))
        }

      case .navigateSearchNext:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.navigateSearchNext(worktree))
        }

      case .navigateSearchPrevious:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.navigateSearchPrevious(worktree))
        }

      case .endSearch:
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.endSearch(worktree))
        }

      case .settings(.repositorySettings(.delegate(.settingsChanged(let rootURL)))):
        guard let selectedWorktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID),
          selectedWorktree.repositoryRootURL == rootURL
        else {
          return .none
        }
        let worktreeID = selectedWorktree.id
        @Shared(.repositorySettings(rootURL)) var repositorySettings
        return .send(.worktreeSettingsLoaded(repositorySettings, worktreeID: worktreeID))

      case .worktreeSettingsLoaded(let settings, let worktreeID):
        guard state.repositories.selectedWorktreeID == worktreeID else {
          return .none
        }
        @Shared(.settingsFile) var settingsFile
        let normalizedDefaultEditorID = OpenWorktreeAction.normalizedDefaultEditorID(
          settingsFile.global.defaultEditorID
        )
        state.openActionSelection = OpenWorktreeAction.fromSettingsID(
          settings.openActionID,
          defaultEditorID: normalizedDefaultEditorID
        )
        state.selectedRunScript = settings.runScript
        return .none

      case .deeplinkReceived(let url):
        let deeplinkClient = deeplinkClient
        guard let parsed = deeplinkClient.parse(url) else {
          deeplinkLogger.warning("Failed to parse deeplink URL: \(url)")
          if url.scheme == "supacool" {
            state.alert = AlertState {
              TextState("Invalid deeplink")
            } actions: {
              ButtonState(role: .cancel, action: .dismiss) {
                TextState("OK")
              }
            } message: {
              TextState("The deeplink URL could not be recognized: \(url.absoluteString)")
            }
          }
          return .none
        }
        guard state.repositories.isInitialLoadComplete else {
          state.pendingDeeplinks.append(parsed)
          return .none
        }
        return .send(.deeplink(parsed))

      case .deeplink(let deeplink):
        return handleDeeplink(deeplink, state: &state)

      case .deeplinkCheatsheetOpened:
        state.isDeeplinkCheatsheetRequested = false
        return .none

      case .systemNotificationsPermissionFailed(let errorMessage):
        return .concatenate(
          .send(.settings(.setSystemNotificationsEnabled(false))),
          .send(.settings(.showNotificationPermissionAlert(errorMessage: errorMessage)))
        )

      case .alert(.dismiss):
        state.alert = nil
        return .none

      case .alert(.presented(.confirmQuit)):
        analyticsClient.capture("app_quit", nil)
        state.alert = nil
        return .run { @MainActor _ in
          NSApplication.shared.terminate(nil)
        }

      case .alert:
        return .none

      case .deeplinkInputConfirmation(
        .presented(.delegate(.confirm(let worktreeID, let confirmedAction, let alwaysAllow)))):
        state.deeplinkInputConfirmation = nil
        // The initial deeplink dispatch already selected the worktree via
        // `handleWorktreeDeeplink`. Re-dispatch only the action effect, skipping
        // the redundant select.
        let actionEffect = worktreeActionEffect(
          worktreeID: worktreeID,
          action: confirmedAction,
          state: &state,
          bypassConfirmation: true,
        )
        guard alwaysAllow else { return actionEffect }
        return .concatenate(
          .send(.settings(.setAllowArbitraryDeeplinkInput(true))),
          actionEffect,
        )

      case .deeplinkInputConfirmation(.presented(.delegate(.cancel))):
        state.deeplinkInputConfirmation = nil
        return .none

      case .deeplinkInputConfirmation:
        return .none

      case .repositories(.repositoriesLoaded), .repositories(.openRepositoriesFinished):
        // Flush pending deeplinks after initial load completes, even when repositoriesChanged
        // delegate does not fire (e.g., zero repos loaded with no state change).
        guard !state.pendingDeeplinks.isEmpty else { return .none }
        let pending = state.pendingDeeplinks
        state.pendingDeeplinks.removeAll()
        return .merge(pending.map { .send(.deeplink($0)) })

      case .repositories:
        return .none

      case .settings:
        return .none

      case .updates:
        return .none

      case .commandPalette(.delegate(.selectWorktree(let worktreeID))):
        return .send(.repositories(.selectWorktree(worktreeID)))

      case .commandPalette(.delegate(.openSession(let sessionID))):
        guard state.board.sessions.contains(where: { $0.id == sessionID }) else {
          return .none
        }
        return .send(.board(.focusSession(id: sessionID)))

      case .commandPalette(.delegate(.checkForUpdates)):
        return .send(.updates(.checkForUpdates))

      case .commandPalette(.delegate(.openSettings)):
        return .send(.settings(.setSelection(.general)))

      case .commandPalette(.delegate(.newWorktree)):
        return .send(.repositories(.createRandomWorktree))

      case .commandPalette(.delegate(.openRepository)):
        return .send(.repositories(.setOpenPanelPresented(true)))

      case .commandPalette(.delegate(.removeWorktree(let worktreeID, let repositoryID))):
        return .send(.repositories(.requestDeleteWorktree(worktreeID, repositoryID)))

      case .commandPalette(.delegate(.archiveWorktree(let worktreeID, let repositoryID))):
        return .send(.repositories(.requestArchiveWorktree(worktreeID, repositoryID)))

      case .commandPalette(.delegate(.viewArchivedWorktrees)):
        return .send(.repositories(.selectArchivedWorktrees))

      case .commandPalette(.delegate(.refreshWorktrees)):
        return .send(.repositories(.refreshWorktrees))

      case .commandPalette(.delegate(.ghosttyCommand(let action))):
        guard let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) else {
          return .none
        }
        return .run { _ in
          await terminalClient.send(.performBindingAction(worktree, action: action))
        }

      case .commandPalette(.delegate(.openPullRequest(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .openOnGithub)))

      case .commandPalette(.delegate(.markPullRequestReady(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .markReadyForReview)))

      case .commandPalette(.delegate(.mergePullRequest(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .merge)))

      case .commandPalette(.delegate(.closePullRequest(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .close)))

      case .commandPalette(.delegate(.copyFailingJobURL(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .copyFailingJobURL)))

      case .commandPalette(.delegate(.copyCiFailureLogs(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .copyCiFailureLogs)))

      case .commandPalette(.delegate(.rerunFailedJobs(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .rerunFailedJobs)))

      case .commandPalette(.delegate(.openFailingCheckDetails(let worktreeID))):
        return .send(.repositories(.pullRequestAction(worktreeID, .openFailingCheckDetails)))

      #if DEBUG
        case .commandPalette(.delegate(.debugTestToast(let toast))):
          return .send(.repositories(.showToast(toast)))
      #endif

      case .commandPalette:
        return .none

      case .board:
        return .none

      case .terminalEvent(.notificationReceived(let worktreeID, let title, let body)):
        var effects: [Effect<Action>] = [
          .send(.repositories(.worktreeNotificationReceived(worktreeID)))
        ]
        if state.settings.systemNotificationsEnabled {
          // Board sessions key their terminal state by `worktreeID`, so it
          // identifies the session a hook notification belongs to.
          let sessionID = state.board.sessions.first { $0.worktreeID == worktreeID }?.id
          effects.append(
            .run { _ in
              await systemNotificationClient.send(title, body, sessionID)
            }
          )
        }
        if state.settings.notificationSoundEnabled && !state.settings.systemNotificationsEnabled {
          effects.append(
            .run { _ in
              await notificationSoundClient.play()
            }
          )
        }
        return .merge(effects)

      case .terminalEvent(.notificationIndicatorChanged(let count)):
        state.notificationIndicatorCount = count
        return .run { _ in
          await MainActor.run {
            NSApplication.shared.dockTile.badgeLabel = nil
          }
        }

      case .terminalEvent(.commandPaletteToggleRequested(let worktreeID)):
        if state.commandPalette.isPresented {
          return .send(.commandPalette(.setPresented(false)))
        }
        return .merge(
          .send(.repositories(.selectWorktree(worktreeID))),
          .send(.commandPalette(.setPresented(true)))
        )
      case .terminalEvent(.setupScriptConsumed(let worktreeID)):
        return .send(.repositories(.consumeSetupScript(worktreeID)))

      case .terminalEvent(.blockingScriptCompleted(let worktreeID, let kind, let exitCode, let tabId)):
        switch kind {
        case .run:
          return .send(.repositories(.runScriptCompleted(worktreeID: worktreeID, exitCode: exitCode, tabId: tabId)))
        case .archive:
          return .send(.repositories(.archiveScriptCompleted(worktreeID: worktreeID, exitCode: exitCode, tabId: tabId)))
        case .delete:
          return .send(.repositories(.deleteScriptCompleted(worktreeID: worktreeID, exitCode: exitCode, tabId: tabId)))
        }

      case .terminalEvent(.agentTurnEnded(let worktreeID, let tabID, let surfaceID, let agent, let message)):
        return .send(
          .board(
            .reviewLoopAgentTurnEnded(
              worktreeID: worktreeID,
              tabID: tabID,
              surfaceID: surfaceID,
              agent: agent,
              message: message
            )
          )
        )

      case .terminalEvent(.selectionPinned(let worktreeID, let tabID, let surfaceID, let text)):
        return .send(
          .board(.pinTerminalSelection(worktreeID: worktreeID, tabID: tabID, surfaceID: surfaceID, text: text))
        )

      case .terminalEvent:
        return .none
      }
    }
    core
    Scope(state: \.repositories, action: \.repositories) {
      RepositoriesFeature()
    }
    Scope(state: \.settings, action: \.settings) {
      SettingsFeature()
    }
    Scope(state: \.updates, action: \.updates) {
      UpdatesFeature()
    }
    Scope(state: \.commandPalette, action: \.commandPalette) {
      CommandPaletteFeature()
    }
    Scope(state: \.board, action: \.board) {
      BoardFeature()
    }
    .ifLet(\.$deeplinkInputConfirmation, action: \.deeplinkInputConfirmation) {
      DeeplinkInputConfirmationFeature()
    }
  }

  /// Resolves a `Worktree` value for a session whose card is being torn
  /// down. The terminal manager keys its `WorktreeTerminalState` map by
  /// `worktree.id` only, so even when the live `Worktree` record has
  /// been pruned (repo unregistered, worktree path changed mid-flight),
  /// a shim built from `worktreeID` is enough to find and destroy the
  /// PTY tab. Returning non-optional is deliberate: we used to gate
  /// `destroyTab` on this lookup, which leaked claude processes
  /// whenever a session was removed after its repo went away.
  private func resolveBoardSessionWorktree(
    repositoryID: Repository.ID,
    worktreeID: Worktree.ID,
    state: RepositoriesFeature.State
  ) -> Worktree {
    if let worktree = state.worktree(for: worktreeID) {
      return worktree
    }
    if repositoryID == worktreeID, let repository = state.repositories[id: repositoryID] {
      let rootURL = repository.rootURL.standardizedFileURL
      return Worktree(
        id: rootURL.path(percentEncoded: false),
        name: repository.name,
        detail: "",
        workingDirectory: rootURL,
        repositoryRootURL: rootURL
      )
    }
    let url = URL(fileURLWithPath: worktreeID).standardizedFileURL
    let repositoryRootURL =
      state.repositories[id: repositoryID]?.rootURL.standardizedFileURL ?? url
    return Worktree(
      id: worktreeID,
      name: url.lastPathComponent,
      detail: "",
      workingDirectory: url,
      repositoryRootURL: repositoryRootURL
    )
  }

  // MARK: - Deeplink handling.

  // MARK: Deeplink dispatch.

  private func handleDeeplink(
    _ deeplink: Deeplink,
    state: inout State
  ) -> Effect<Action> {
    switch deeplink {
    case .open:
      return .run { @MainActor _ in
        let app = NSApplication.shared
        guard let window = app.windows.first(where: { $0.identifier?.rawValue == WindowID.main })
        else {
          app.activate()
          return
        }
        if window.isMiniaturized {
          window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        app.activate()
      }
    case .help:
      state.isDeeplinkCheatsheetRequested = true
      return .none
    case .worktree(let worktreeID, let action):
      return handleWorktreeDeeplink(worktreeID: worktreeID, action: action, state: &state)
    case .repoOpen(let path):
      return .send(.repositories(.openRepositories([path])))
    case .repoWorktreeNew(let repositoryID, let branch, let baseRef, let fetchOrigin):
      guard state.repositories.repositories[id: repositoryID] != nil else {
        deeplinkLogger.warning("Repository not found: \(repositoryID)")
        state.alert = AlertState {
          TextState("Repository not found")
        } actions: {
          ButtonState(role: .cancel, action: .dismiss) {
            TextState("OK")
          }
        } message: {
          TextState("No repository matching the deeplink could be found.")
        }
        return .none
      }
      guard let branch else {
        return .send(.repositories(.createRandomWorktreeInRepository(repositoryID)))
      }
      return .send(
        .repositories(
          .createWorktreeInRepository(
            repositoryID: repositoryID,
            nameSource: .explicit(branch),
            baseRefSource: baseRef.map { .explicit($0) } ?? .repositorySetting,
            fetchOrigin: fetchOrigin,
          )
        )
      )
    case .settings(let section):
      return handleSettingsDeeplink(section: section)
    case .settingsRepo(let repositoryID):
      guard state.repositories.repositories[id: repositoryID] != nil else {
        deeplinkLogger.warning("Repository not found for settings deeplink: \(repositoryID)")
        state.alert = AlertState {
          TextState("Repository not found")
        } actions: {
          ButtonState(role: .cancel, action: .dismiss) {
            TextState("OK")
          }
        } message: {
          TextState("No repository matching the deeplink could be found.")
        }
        return .none
      }
      return .send(.settings(.setSelection(.repository(repositoryID))))
    }
  }

  // MARK: Worktree deeplink dispatch.

  private func handleWorktreeDeeplink(
    worktreeID rawWorktreeID: Worktree.ID,
    action: Deeplink.WorktreeAction,
    state: inout State,
    bypassConfirmation: Bool = false
  ) -> Effect<Action> {
    let worktreeID = resolveWorktreeID(rawWorktreeID, state: state)
    guard state.repositories.worktree(for: worktreeID) != nil else {
      deeplinkLogger.warning("Worktree not found: \(rawWorktreeID)")
      state.alert = AlertState {
        TextState("Worktree not found")
      } actions: {
        ButtonState(role: .cancel, action: .dismiss) {
          TextState("OK")
        }
      } message: {
        TextState("No worktree matching the deeplink could be found. It may have been removed.")
      }
      return .none
    }

    let selectEffect: Effect<Action> =
      .send(.repositories(.selectWorktree(worktreeID, focusTerminal: true)))
    let actionEffect = worktreeActionEffect(
      worktreeID: worktreeID,
      action: action,
      state: &state,
      bypassConfirmation: bypassConfirmation,
    )
    return .concatenate(selectEffect, actionEffect)
  }

  // swiftlint:disable:next cyclomatic_complexity function_body_length
  private func worktreeActionEffect(
    worktreeID: Worktree.ID,
    action: Deeplink.WorktreeAction,
    state: inout State,
    bypassConfirmation: Bool
  ) -> Effect<Action> {
    switch action {
    case .select:
      return .none
    case .run:
      return .send(.runScript)
    case .stop:
      return .send(.stopRunScript)
    case .archive:
      guard let repositoryID = resolveRepositoryID(for: worktreeID, label: "archive", state: &state) else {
        return .none
      }
      return .send(.repositories(.requestArchiveWorktree(worktreeID, repositoryID)))
    case .unarchive:
      return .send(.repositories(.unarchiveWorktree(worktreeID)))
    case .delete:
      return deeplinkDeleteWorktreeEffect(
        worktreeID: worktreeID,
        action: action,
        state: &state,
        bypassConfirmation: bypassConfirmation,
      )
    case .pin:
      return .send(.repositories(.pinWorktree(worktreeID)))
    case .unpin:
      return .send(.repositories(.unpinWorktree(worktreeID)))
    case .tab(let tabID):
      guard validateTab(worktreeID: worktreeID, tabID: tabID, state: &state) else { return .none }
      return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
        .selectTab(worktree, tabID: TerminalTabID(rawValue: tabID))
      }
    case .tabNew(let input, let id):
      guard let input, !input.isEmpty else {
        return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
          .createTab(worktree, runSetupScriptIfNew: true, id: id)
        }
      }
      if requiresInputConfirmation(state: state, bypassConfirmation: bypassConfirmation) {
        presentDeeplinkConfirmation(
          worktreeID: worktreeID, message: .command(input),
          action: action, state: &state)
        return .none
      }
      return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
        .createTabWithInput(worktree, input: input, runSetupScriptIfNew: false, id: id)
      }
    case .tabDestroy(let tabID):
      guard validateTab(worktreeID: worktreeID, tabID: tabID, state: &state) else { return .none }
      guard bypassConfirmation || state.settings.allowArbitraryDeeplinkInput else {
        presentDeeplinkConfirmation(
          worktreeID: worktreeID, message: .confirmation("Close tab \(tabID.uuidString.prefix(8))…?"),
          action: action, state: &state)
        return .none
      }
      return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
        .destroyTab(worktree, tabID: TerminalTabID(rawValue: tabID))
      }
    case .surface(let tabID, let surfaceID, let input):
      guard validateSurface(worktreeID: worktreeID, tabID: tabID, surfaceID: surfaceID, state: &state) else {
        return .none
      }
      if let input, !input.isEmpty,
        requiresInputConfirmation(state: state, bypassConfirmation: bypassConfirmation)
      {
        presentDeeplinkConfirmation(
          worktreeID: worktreeID, message: .command(input),
          action: action, state: &state)
        return .none
      }
      return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
        .focusSurface(worktree, tabID: TerminalTabID(rawValue: tabID), surfaceID: surfaceID, input: input)
      }
    case .surfaceSplit(let tabID, let surfaceID, let direction, let input, let id):
      guard validateSurface(worktreeID: worktreeID, tabID: tabID, surfaceID: surfaceID, state: &state) else {
        return .none
      }
      if let input, !input.isEmpty,
        requiresInputConfirmation(state: state, bypassConfirmation: bypassConfirmation)
      {
        presentDeeplinkConfirmation(
          worktreeID: worktreeID, message: .command(input),
          action: action, state: &state)
        return .none
      }
      return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
        .splitSurface(
          worktree, tabID: TerminalTabID(rawValue: tabID), surfaceID: surfaceID,
          direction: direction, input: input, id: id)
      }
    case .surfaceDestroy(let tabID, let surfaceID):
      guard validateSurface(worktreeID: worktreeID, tabID: tabID, surfaceID: surfaceID, state: &state) else {
        return .none
      }
      guard bypassConfirmation || state.settings.allowArbitraryDeeplinkInput else {
        presentDeeplinkConfirmation(
          worktreeID: worktreeID, message: .confirmation("Close surface \(surfaceID.uuidString.prefix(8))…?"),
          action: action, state: &state)
        return .none
      }
      return sendTerminalCommand(worktreeID: worktreeID, state: state) { worktree in
        .destroySurface(worktree, tabID: TerminalTabID(rawValue: tabID), surfaceID: surfaceID)
      }
    }
  }

  private func deeplinkDeleteWorktreeEffect(
    worktreeID: Worktree.ID,
    action: Deeplink.WorktreeAction,
    state: inout State,
    bypassConfirmation: Bool
  ) -> Effect<Action> {
    guard let repositoryID = resolveRepositoryID(for: worktreeID, label: "delete", state: &state) else {
      return .none
    }
    if let worktree = state.repositories.worktree(for: worktreeID),
      state.repositories.isMainWorktree(worktree)
    {
      state.alert = AlertState {
        TextState("Delete not allowed")
      } actions: {
        ButtonState(role: .cancel, action: .dismiss) {
          TextState("OK")
        }
      } message: {
        TextState("Deleting the main worktree is not allowed.")
      }
      return .none
    }
    let worktreeName = state.repositories.worktree(for: worktreeID)?.name ?? worktreeID
    guard bypassConfirmation || state.settings.allowArbitraryDeeplinkInput else {
      presentDeeplinkConfirmation(
        worktreeID: worktreeID,
        message: .confirmation("Delete worktree \"\(worktreeName)\"?"),
        action: action,
        state: &state,
      )
      return .none
    }
    return .send(.repositories(.deleteWorktreeConfirmed(worktreeID, repositoryID)))
  }

  private func resolveRepositoryID(
    for worktreeID: Worktree.ID,
    label: String,
    state: inout State
  ) -> Repository.ID? {
    guard let repositoryID = state.repositories.repositoryID(containing: worktreeID) else {
      deeplinkLogger.warning("Repository not found for worktree \(worktreeID) during \(label)")
      state.alert = AlertState {
        TextState("\(label.capitalized) failed")
      } actions: {
        ButtonState(role: .cancel, action: .dismiss) {
          TextState("OK")
        }
      } message: {
        TextState("Could not resolve the repository for this worktree.")
      }
      return nil
    }
    return repositoryID
  }

  // MARK: Confirmation helpers.

  /// Returns `true` when neither `bypassConfirmation` nor the allow-arbitrary setting is active.
  private func requiresInputConfirmation(
    state: State,
    bypassConfirmation: Bool
  ) -> Bool {
    !bypassConfirmation && !state.settings.allowArbitraryDeeplinkInput
  }

  // MARK: Terminal command dispatch.

  private func sendTerminalCommand(
    worktreeID: Worktree.ID,
    state: State,
    command: (Worktree) -> TerminalClient.Command
  ) -> Effect<Action> {
    guard let worktree = state.repositories.worktree(for: worktreeID) else {
      deeplinkLogger.warning("Worktree \(worktreeID) vanished before terminal command could be dispatched.")
      return .none
    }
    let cmd = command(worktree)
    let terminalClient = terminalClient
    return .run { _ in await terminalClient.send(cmd) }
  }

  private func presentDeeplinkConfirmation(
    worktreeID: Worktree.ID,
    message: DeeplinkConfirmationMessage,
    action: Deeplink.WorktreeAction,
    state: inout State
  ) {
    let worktreeName = state.repositories.worktree(for: worktreeID)?.name ?? "Unknown"
    let repoName = state.repositories.repositoryID(containing: worktreeID)
      .flatMap { state.repositories.repositories[id: $0]?.name }
    state.deeplinkInputConfirmation = DeeplinkInputConfirmationFeature.State(
      worktreeID: worktreeID,
      worktreeName: worktreeName,
      repositoryName: repoName,
      message: message,
      action: action,
    )
  }

  // MARK: Validation helpers.

  /// Validates that a tab exists in the given worktree, showing an alert if not.
  private func validateTab(
    worktreeID: Worktree.ID,
    tabID: UUID,
    state: inout State
  ) -> Bool {
    guard terminalClient.tabExists(worktreeID, TerminalTabID(rawValue: tabID)) else {
      deeplinkLogger.warning("Tab \(tabID) not found in worktree \(worktreeID)")
      state.alert = AlertState {
        TextState("Tab not found")
      } actions: {
        ButtonState(role: .cancel, action: .dismiss) {
          TextState("OK")
        }
      } message: {
        TextState("No tab matching the deeplink could be found. It may have been closed.")
      }
      return false
    }
    return true
  }

  /// Validates that a tab and surface exist in the given worktree, showing an alert if not.
  private func validateSurface(
    worktreeID: Worktree.ID,
    tabID: UUID,
    surfaceID: UUID,
    state: inout State
  ) -> Bool {
    guard validateTab(worktreeID: worktreeID, tabID: tabID, state: &state) else { return false }
    guard terminalClient.surfaceExists(worktreeID, TerminalTabID(rawValue: tabID), surfaceID) else {
      deeplinkLogger.warning("Surface \(surfaceID) not found in tab \(tabID) of worktree \(worktreeID)")
      state.alert = AlertState {
        TextState("Surface not found")
      } actions: {
        ButtonState(role: .cancel, action: .dismiss) {
          TextState("OK")
        }
      } message: {
        TextState("No surface matching the deeplink could be found. It may have been closed.")
      }
      return false
    }
    return true
  }

  /// Resolves a worktree ID, trying the raw value first then appending a trailing
  /// slash since stored IDs derived from `standardizedFileURL` for directories include one.
  private func resolveWorktreeID(
    _ rawID: Worktree.ID,
    state: State
  ) -> Worktree.ID {
    guard state.repositories.worktree(for: rawID) == nil else { return rawID }
    let alternate = rawID + "/"
    guard state.repositories.worktree(for: alternate) != nil else { return rawID }
    return alternate
  }

  // MARK: Stale hook check.

  /// On every app launch, verify that the on-disk hook payload matches what
  /// this build expects. If any hook slot is `.stale`, push one tray card
  /// so the user can reinstall. `.missing` is intentionally ignored — it
  /// means the user never installed that hook, not that something drifted.
  private func checkStaleHooksEffect() -> Effect<Action> {
    let claude = claudeSettingsClient
    let codex = codexSettingsClient
    let piSettings = piSettingsClient
    let uuid = uuid
    return .run { send in
      async let claudeProgress = claude.checkInstallState(true)
      async let claudeNotifications = claude.checkInstallState(false)
      async let codexProgress = codex.checkInstallState(true)
      async let codexNotifications = codex.checkInstallState(false)
      async let piExtension = piSettings.checkInstallState()
      let results: [(AgentHookSlot, AgentHookSettingsFileInstaller.InstallState)] = await [
        (.claudeProgress, claudeProgress),
        (.claudeNotifications, claudeNotifications),
        (.codexProgress, codexProgress),
        (.codexNotifications, codexNotifications),
        (.piExtension, piExtension),
      ]
      let staleSlots = results.compactMap { slot, state in
        state == .stale ? slot : nil
      }
      guard !staleSlots.isEmpty else { return }
      let card = TrayCard(id: uuid(), kind: .staleHooks(slots: staleSlots))
      await send(.board(.trayCardPushed(card)))
    }
  }

  // MARK: Getting Started evaluation.

  /// Collect live "is the user done with task X?" signals for every
  /// Getting Started card, filter out anything the user has parked via
  /// Skip, and dispatch the result to BoardFeature. Cheap enough to run
  /// on launch, scene activation, and after each relevant state change
  /// (repo add, hook install success). The board's reducer shoulders
  /// the presentation decision.
  private func evaluateGettingStartedEffect(state: State) -> Effect<Action> {
    let hasRepositories = !state.repositories.repositories.isEmpty
    let hasRemoteHosts = !state.board.remoteHosts.isEmpty
    let skipped = Set(state.board.skippedGettingStartedTasks)
    let claude = claudeSettingsClient
    let codex = codexSettingsClient
    return .run { send in
      async let claudeProgressInstalled = claude.checkInstalled(true)
      async let claudeNotificationsInstalled = claude.checkInstalled(false)
      async let codexProgressInstalled = codex.checkInstalled(true)
      async let codexNotificationsInstalled = codex.checkInstalled(false)
      let hooks = await [
        claudeProgressInstalled,
        claudeNotificationsInstalled,
        codexProgressInstalled,
        codexNotificationsInstalled,
      ]
      let hasAllHooksInstalled = hooks.allSatisfy { $0 }
      let pending = GettingStartedEvaluator.pending(
        hasRepositories: hasRepositories,
        hasAllHooksInstalled: hasAllHooksInstalled,
        hasRemoteHosts: hasRemoteHosts,
        skipped: skipped
      )
      await send(.board(.gettingStartedEvaluated(pending: pending)))
    }
  }

  // MARK: Settings deeplink.

  private func handleSettingsDeeplink(section: Deeplink.DeeplinkSettingsSection?) -> Effect<Action> {
    guard let section else {
      return .send(.settings(.setSelection(.general)))
    }
    let settingsSection: SettingsSection =
      switch section {
      case .general: .general
      case .notifications: .notifications
      case .worktrees: .worktree
      case .codingAgents: .codingAgents
      case .shortcuts: .shortcuts
      case .updates: .updates
      case .github: .github
      }
    return .send(.settings(.setSelection(settingsSection)))
  }
}
