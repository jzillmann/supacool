nonisolated enum AutoDeletePeriod: Int, Codable, CaseIterable, Comparable, Sendable {
  #if DEBUG
    case immediately = 0
  #endif
  case oneDay = 1
  case threeDays = 3
  case sevenDays = 7
  case fourteenDays = 14
  case thirtyDays = 30

  var label: String {
    switch self {
    #if DEBUG
      case .immediately: "Immediately (debug)"
    #endif
    case .oneDay: "After 1 day"
    case .threeDays: "After 3 days"
    case .sevenDays: "After 7 days"
    case .fourteenDays: "After 14 days"
    case .thirtyDays: "After 30 days"
    }
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

nonisolated struct GlobalSettings: Codable, Equatable, Sendable {
  var appearanceMode: AppearanceMode
  var defaultEditorID: String
  var confirmBeforeQuit: Bool
  var updateChannel: UpdateChannel
  var updatesAutomaticallyCheckForUpdates: Bool
  var updatesAutomaticallyDownloadUpdates: Bool
  var inAppNotificationsEnabled: Bool
  var notificationSoundEnabled: Bool
  var systemNotificationsEnabled: Bool
  var moveNotifiedWorktreeToTop: Bool
  var analyticsEnabled: Bool
  var crashReportsEnabled: Bool
  var githubIntegrationEnabled: Bool
  var deleteBranchOnDeleteWorktree: Bool
  var mergedWorktreeAction: MergedWorktreeAction?
  var promptForWorktreeCreation: Bool
  var fetchOriginBeforeWorktreeCreation: Bool
  var defaultWorktreeBaseDirectoryPath: String?
  var copyIgnoredOnWorktreeCreate: Bool
  var copyUntrackedOnWorktreeCreate: Bool
  var pullRequestMergeStrategy: PullRequestMergeStrategy
  var terminalThemeSyncEnabled: Bool
  var restoreTerminalLayoutEnabled: Bool
  var hideSingleTabBar: Bool
  var allowArbitraryDeeplinkInput: Bool
  var autoDeleteArchivedWorktreesAfterDays: AutoDeletePeriod?
  var shortcutOverrides: [AppShortcutID: AppShortcutOverride]
  /// Bundle id of the browser general web links (PRs, tickets) open in.
  /// `nil` = the system default handler.
  var preferredBrowserBundleID: String?
  /// Browser for a workspace's own server links. `nil` = follow
  /// `preferredBrowserBundleID`. Resolved via `GlobalSettings.browser(for:)`.
  var localServerBrowser: BrowserChoice?
  /// Remote-control plane: when true, the embedded MCP server listens on
  /// `127.0.0.1:remoteControlServerPort` (bearer-token gated).
  var remoteControlServerEnabled: Bool
  var remoteControlServerPort: Int
  /// The first default. It sits in centrum_backend's `dev` port slots (files =
  /// 4443 + slot), whose `dev stop` SIGKILLs any process on a slot's port — twice
  /// it killed Supacool. Decoding moves it to the current default.
  static let legacyRemoteControlServerPort = 4519
  /// Write tools (send_input, resume/rerun) are a separate opt-in on top of
  /// the read-only server — injecting terminal input is arbitrary command
  /// execution. Checked per request; no server restart involved.
  var remoteControlServerAllowsWrites: Bool

  static let `default` = GlobalSettings(
    appearanceMode: .dark,
    defaultEditorID: OpenWorktreeAction.automaticSettingsID,
    confirmBeforeQuit: true,
    updateChannel: .stable,
    updatesAutomaticallyCheckForUpdates: true,
    updatesAutomaticallyDownloadUpdates: false,
    inAppNotificationsEnabled: true,
    notificationSoundEnabled: true,
    systemNotificationsEnabled: false,
    moveNotifiedWorktreeToTop: true,
    analyticsEnabled: true,
    crashReportsEnabled: true,
    githubIntegrationEnabled: true,
    deleteBranchOnDeleteWorktree: true,
    mergedWorktreeAction: nil,
    promptForWorktreeCreation: true,
    fetchOriginBeforeWorktreeCreation: true,
    copyIgnoredOnWorktreeCreate: false,
    copyUntrackedOnWorktreeCreate: false,
    pullRequestMergeStrategy: .merge,
    terminalThemeSyncEnabled: false,
    restoreTerminalLayoutEnabled: false,
    hideSingleTabBar: false,
    allowArbitraryDeeplinkInput: false,
    defaultWorktreeBaseDirectoryPath: nil,
    autoDeleteArchivedWorktreesAfterDays: nil,
    shortcutOverrides: [:],
    preferredBrowserBundleID: nil,
    localServerBrowser: nil,
    remoteControlServerEnabled: false,
    remoteControlServerPort: 47519,
    remoteControlServerAllowsWrites: false
  )

  init(
    appearanceMode: AppearanceMode,
    defaultEditorID: String,
    confirmBeforeQuit: Bool,
    updateChannel: UpdateChannel,
    updatesAutomaticallyCheckForUpdates: Bool,
    updatesAutomaticallyDownloadUpdates: Bool,
    inAppNotificationsEnabled: Bool,
    notificationSoundEnabled: Bool,
    systemNotificationsEnabled: Bool = false,
    moveNotifiedWorktreeToTop: Bool,
    analyticsEnabled: Bool,
    crashReportsEnabled: Bool,
    githubIntegrationEnabled: Bool,
    deleteBranchOnDeleteWorktree: Bool,
    mergedWorktreeAction: MergedWorktreeAction? = nil,
    promptForWorktreeCreation: Bool,
    fetchOriginBeforeWorktreeCreation: Bool = true,
    copyIgnoredOnWorktreeCreate: Bool = false,
    copyUntrackedOnWorktreeCreate: Bool = false,
    pullRequestMergeStrategy: PullRequestMergeStrategy = .merge,
    terminalThemeSyncEnabled: Bool = false,
    restoreTerminalLayoutEnabled: Bool = false,
    hideSingleTabBar: Bool = false,
    allowArbitraryDeeplinkInput: Bool = false,
    defaultWorktreeBaseDirectoryPath: String? = nil,
    autoDeleteArchivedWorktreesAfterDays: AutoDeletePeriod? = nil,
    shortcutOverrides: [AppShortcutID: AppShortcutOverride] = [:],
    preferredBrowserBundleID: String? = nil,
    localServerBrowser: BrowserChoice? = nil,
    remoteControlServerEnabled: Bool = false,
    remoteControlServerPort: Int = 47519,
    remoteControlServerAllowsWrites: Bool = false
  ) {
    self.appearanceMode = appearanceMode
    self.defaultEditorID = defaultEditorID
    self.confirmBeforeQuit = confirmBeforeQuit
    self.updateChannel = updateChannel
    self.updatesAutomaticallyCheckForUpdates = updatesAutomaticallyCheckForUpdates
    self.updatesAutomaticallyDownloadUpdates = updatesAutomaticallyDownloadUpdates
    self.inAppNotificationsEnabled = inAppNotificationsEnabled
    self.notificationSoundEnabled = notificationSoundEnabled
    self.systemNotificationsEnabled = systemNotificationsEnabled
    self.moveNotifiedWorktreeToTop = moveNotifiedWorktreeToTop
    self.analyticsEnabled = analyticsEnabled
    self.crashReportsEnabled = crashReportsEnabled
    self.githubIntegrationEnabled = githubIntegrationEnabled
    self.deleteBranchOnDeleteWorktree = deleteBranchOnDeleteWorktree
    self.mergedWorktreeAction = mergedWorktreeAction
    self.promptForWorktreeCreation = promptForWorktreeCreation
    self.fetchOriginBeforeWorktreeCreation = fetchOriginBeforeWorktreeCreation
    self.copyIgnoredOnWorktreeCreate = copyIgnoredOnWorktreeCreate
    self.copyUntrackedOnWorktreeCreate = copyUntrackedOnWorktreeCreate
    self.pullRequestMergeStrategy = pullRequestMergeStrategy
    self.terminalThemeSyncEnabled = terminalThemeSyncEnabled
    self.restoreTerminalLayoutEnabled = restoreTerminalLayoutEnabled
    self.hideSingleTabBar = hideSingleTabBar
    self.allowArbitraryDeeplinkInput = allowArbitraryDeeplinkInput
    self.defaultWorktreeBaseDirectoryPath = defaultWorktreeBaseDirectoryPath
    self.autoDeleteArchivedWorktreesAfterDays = autoDeleteArchivedWorktreesAfterDays
    self.shortcutOverrides = shortcutOverrides
    self.preferredBrowserBundleID = preferredBrowserBundleID
    self.localServerBrowser = localServerBrowser
    self.remoteControlServerEnabled = remoteControlServerEnabled
    self.remoteControlServerPort = remoteControlServerPort
    self.remoteControlServerAllowsWrites = remoteControlServerAllowsWrites
  }

  /// Keys for reading renamed settings fields that no longer
  /// match the auto-synthesized CodingKeys.
  private struct LegacyCodingKey: CodingKey {
    var stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { nil }
  }

  /// `try?` intentionally swallows decoding errors (e.g. unrecognized raw values
  /// from a future app version) and falls through to the legacy migration path,
  /// which defaults to `nil`. Silently resetting the preference is acceptable
  /// because `nil` (do nothing) is the safest default.
  private static func decodeMergedWorktreeAction(from decoder: any Decoder) throws -> MergedWorktreeAction? {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let legacy = try decoder.container(keyedBy: LegacyCodingKey.self)
    if let action = try? container.decodeIfPresent(MergedWorktreeAction.self, forKey: .mergedWorktreeAction) {
      return action
    }
    if let legacyBool = try legacy.decodeIfPresent(
      Bool.self,
      forKey: LegacyCodingKey(stringValue: "automaticallyArchiveMergedWorktrees")!
    ) {
      return legacyBool ? .archive : Self.default.mergedWorktreeAction
    }
    return Self.default.mergedWorktreeAction
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    appearanceMode =
      (try? container.decodeIfPresent(AppearanceMode.self, forKey: .appearanceMode))
      ?? Self.default.appearanceMode
    defaultEditorID =
      try container.decodeIfPresent(String.self, forKey: .defaultEditorID)
      ?? Self.default.defaultEditorID
    confirmBeforeQuit =
      try container.decodeIfPresent(Bool.self, forKey: .confirmBeforeQuit)
      ?? Self.default.confirmBeforeQuit
    updateChannel =
      try container.decodeIfPresent(UpdateChannel.self, forKey: .updateChannel)
      ?? Self.default.updateChannel
    updatesAutomaticallyCheckForUpdates =
      try container.decodeIfPresent(Bool.self, forKey: .updatesAutomaticallyCheckForUpdates)
      ?? Self.default.updatesAutomaticallyCheckForUpdates
    updatesAutomaticallyDownloadUpdates =
      try container.decodeIfPresent(Bool.self, forKey: .updatesAutomaticallyDownloadUpdates)
      ?? Self.default.updatesAutomaticallyDownloadUpdates
    inAppNotificationsEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .inAppNotificationsEnabled)
      ?? Self.default.inAppNotificationsEnabled
    notificationSoundEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .notificationSoundEnabled)
      ?? Self.default.notificationSoundEnabled
    systemNotificationsEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .systemNotificationsEnabled)
      ?? Self.default.systemNotificationsEnabled
    moveNotifiedWorktreeToTop =
      try container.decodeIfPresent(Bool.self, forKey: .moveNotifiedWorktreeToTop)
      ?? Self.default.moveNotifiedWorktreeToTop
    analyticsEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .analyticsEnabled)
      ?? Self.default.analyticsEnabled
    crashReportsEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .crashReportsEnabled)
      ?? Self.default.crashReportsEnabled
    githubIntegrationEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .githubIntegrationEnabled)
      ?? Self.default.githubIntegrationEnabled
    deleteBranchOnDeleteWorktree =
      try container.decodeIfPresent(Bool.self, forKey: .deleteBranchOnDeleteWorktree)
      ?? Self.default.deleteBranchOnDeleteWorktree
    mergedWorktreeAction = try Self.decodeMergedWorktreeAction(from: decoder)
    promptForWorktreeCreation =
      try container.decodeIfPresent(Bool.self, forKey: .promptForWorktreeCreation)
      ?? Self.default.promptForWorktreeCreation
    fetchOriginBeforeWorktreeCreation =
      try container.decodeIfPresent(Bool.self, forKey: .fetchOriginBeforeWorktreeCreation)
      ?? Self.default.fetchOriginBeforeWorktreeCreation
    copyIgnoredOnWorktreeCreate =
      try container.decodeIfPresent(Bool.self, forKey: .copyIgnoredOnWorktreeCreate)
      ?? Self.default.copyIgnoredOnWorktreeCreate
    copyUntrackedOnWorktreeCreate =
      try container.decodeIfPresent(Bool.self, forKey: .copyUntrackedOnWorktreeCreate)
      ?? Self.default.copyUntrackedOnWorktreeCreate
    pullRequestMergeStrategy =
      try container.decodeIfPresent(PullRequestMergeStrategy.self, forKey: .pullRequestMergeStrategy)
      ?? Self.default.pullRequestMergeStrategy
    terminalThemeSyncEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .terminalThemeSyncEnabled)
      ?? Self.default.terminalThemeSyncEnabled
    restoreTerminalLayoutEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .restoreTerminalLayoutEnabled)
      ?? Self.default.restoreTerminalLayoutEnabled
    hideSingleTabBar =
      try container.decodeIfPresent(Bool.self, forKey: .hideSingleTabBar)
      ?? Self.default.hideSingleTabBar
    allowArbitraryDeeplinkInput =
      try container.decodeIfPresent(Bool.self, forKey: .allowArbitraryDeeplinkInput)
      ?? Self.default.allowArbitraryDeeplinkInput
    defaultWorktreeBaseDirectoryPath =
      try container.decodeIfPresent(String.self, forKey: .defaultWorktreeBaseDirectoryPath)
      ?? Self.default.defaultWorktreeBaseDirectoryPath
    // Reject unrecognized values from corrupted or hand-edited settings files.
    autoDeleteArchivedWorktreesAfterDays =
      (try container.decodeIfPresent(Int.self, forKey: .autoDeleteArchivedWorktreesAfterDays))
      .flatMap(AutoDeletePeriod.init(rawValue:))
      ?? Self.default.autoDeleteArchivedWorktreesAfterDays
    shortcutOverrides =
      try container.decodeIfPresent([AppShortcutID: AppShortcutOverride].self, forKey: .shortcutOverrides)
      ?? Self.default.shortcutOverrides
    preferredBrowserBundleID =
      try container.decodeIfPresent(String.self, forKey: .preferredBrowserBundleID)
      ?? Self.default.preferredBrowserBundleID
    localServerBrowser =
      try container.decodeIfPresent(BrowserChoice.self, forKey: .localServerBrowser)
      ?? Self.default.localServerBrowser
    remoteControlServerEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .remoteControlServerEnabled)
      ?? Self.default.remoteControlServerEnabled
    let decodedPort = try container.decodeIfPresent(Int.self, forKey: .remoteControlServerPort)
    remoteControlServerPort =
      decodedPort == Self.legacyRemoteControlServerPort
      ? Self.default.remoteControlServerPort
      : decodedPort ?? Self.default.remoteControlServerPort
    remoteControlServerAllowsWrites =
      try container.decodeIfPresent(Bool.self, forKey: .remoteControlServerAllowsWrites)
      ?? Self.default.remoteControlServerAllowsWrites
  }
}
