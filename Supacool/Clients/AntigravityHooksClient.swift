import ComposableArchitecture
import Foundation

/// Installs Supacool's agy (Antigravity CLI) hooks as a plugin that Supacool
/// owns completely: `~/.gemini/config/plugins/supacool/`. agy discovers global
/// plugins there, so the user's own `hooks.json` is never touched.
///
/// Wiring (verified against agy 1.5.17):
/// - `PreInvocation` (before every model call) → busy on. `$PPID` is agy itself.
/// - `Stop` → busy off, plus the raw payload as a notification. agy sends
///   camelCase keys and no final message; `AgentHookSocketServer` maps
///   `conversationId` to the session id and reads the final message from
///   `transcriptPath`.
nonisolated struct AntigravityHooksInstaller {
  static let agentName = "antigravity"

  let homeDirectoryURL: URL
  let fileManager: FileManager

  init(
    homeDirectoryURL: URL = SupacoolPaths.spawnedProcessHomeDirectory,
    fileManager: FileManager = .default
  ) {
    self.homeDirectoryURL = homeDirectoryURL
    self.fileManager = fileManager
  }

  var pluginDirectory: URL {
    homeDirectoryURL.appending(path: ".gemini/config/plugins/supacool", directoryHint: .isDirectory)
  }

  var settingsURL: URL {
    homeDirectoryURL.appending(path: ".gemini/antigravity-cli/settings.json", directoryHint: .notDirectory)
  }

  /// Writes the plugin, then trusts `workspace` so agy skips its
  /// "Do you trust this folder?" prompt. agy trusts exact paths only, so
  /// every fresh worktree would ask again.
  func install(trusting workspace: URL) throws {
    try install()
    try trust(workspace)
  }

  /// Adds `workspace` to agy's `trustedWorkspaces`, keeping every other key.
  func trust(_ workspace: URL) throws {
    let path = workspace.standardizedFileURL.path(percentEncoded: false)
    let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    var settings: [String: Any] = [:]
    if let data = fileManager.contents(atPath: settingsURL.path) {
      // Never overwrite a settings file we can't parse: that would wipe the user's agy config.
      guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
      settings = parsed
    }
    var trusted = settings["trustedWorkspaces"] as? [String] ?? []
    guard !trusted.contains(trimmed) else { return }
    trusted.append(trimmed)
    settings["trustedWorkspaces"] = trusted
    try fileManager.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(
      withJSONObject: settings,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    try data.write(to: settingsURL, options: .atomic)
  }

  /// Writes only the files whose content changed.
  func install() throws {
    try fileManager.createDirectory(at: pluginDirectory, withIntermediateDirectories: true)
    for (name, data) in try Self.files() {
      let url = pluginDirectory.appending(path: name, directoryHint: .notDirectory)
      guard fileManager.contents(atPath: url.path) != data else { continue }
      try data.write(to: url, options: .atomic)
    }
  }

  static func files() throws -> [String: Data] {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let busyOn = Handler(command: AgentHookSettingsCommand.busyCommand(active: true), timeout: 5)
    let busyOff = Handler(command: AgentHookSettingsCommand.busyCommand(active: false), timeout: 10)
    let notify = Handler(command: AgentHookSettingsCommand.notificationCommand(agent: agentName), timeout: 10)
    let hooks = ["supacool": ["PreInvocation": [busyOn], "Stop": [busyOff, notify]]]
    return [
      "plugin.json": try encoder.encode(["name": "supacool"]),
      "hooks.json": try encoder.encode(hooks),
    ]
  }

  private struct Handler: Encodable {
    let command: String
    let timeout: Int
  }
}

struct AntigravityHooksClient: Sendable {
  /// Installs the hooks plugin and trusts the given workspace directory.
  var install: @Sendable (_ workspace: URL) async throws -> Void
}

extension AntigravityHooksClient: DependencyKey {
  static let liveValue = Self(install: { try AntigravityHooksInstaller().install(trusting: $0) })
  static let testValue = Self(install: { _ in })
}
