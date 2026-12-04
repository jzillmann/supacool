import Foundation
import Testing

@testable import Supacool

/// Regression tests for the Codex hook payload. Guards the Supacool-added
/// `PreToolUse` (Bash matcher) and `PermissionRequest` entries that
/// (a) clear "Wants Input" the moment Codex resumes from a permission
/// prompt and (b) give the Matrix Board a clean signal that a Codex
/// card is blocked on approval.
struct CodexHookPayloadTests {
  // MARK: - Progress payload.

  @Test func progressPayloadIncludesPreToolUseBusyOnWithBashMatcher() throws {
    let groups = try CodexHookSettings.progressHookGroupsByEvent()
    guard let entries = groups["PreToolUse"], let group = entries.first else {
      Issue.record("Expected PreToolUse entry in Codex progress hooks")
      return
    }
    #expect(group.objectValue?["matcher"]?.stringValue == "Bash")
    let hooks = group.objectValue?["hooks"]?.arrayValue ?? []
    let commands = hooks.compactMap { $0.objectValue?["command"]?.stringValue }
    #expect(commands == [CodexHookSettings.daemonGuard + AgentHookSettingsCommand.busyCommand(active: true)])
  }

  @Test func existingCodexProgressEventsStillPresent() throws {
    let groups = try CodexHookSettings.progressHookGroupsByEvent()
    #expect(groups["UserPromptSubmit"] != nil)
    #expect(groups["Stop"] != nil)
  }

  // MARK: - Notification payload.

  @Test func notificationPayloadIncludesPermissionRequestForward() throws {
    let groups = try CodexHookSettings.notificationHookGroupsByEvent()
    guard let entries = groups["PermissionRequest"], let group = entries.first else {
      Issue.record("Expected PermissionRequest entry in Codex notification hooks")
      return
    }
    let hooks = group.objectValue?["hooks"]?.arrayValue ?? []
    let commands = hooks.compactMap { $0.objectValue?["command"]?.stringValue }
    #expect(commands == [CodexHookSettings.daemonGuard + AgentHookSettingsCommand.notificationCommand(agent: "codex")])
  }

  @Test func notificationPayloadRetainsStopForwarder() throws {
    let groups = try CodexHookSettings.notificationHookGroupsByEvent()
    #expect(groups["Stop"] != nil)
  }

  // MARK: - Daemon guard.

  /// Hooks run inside Codex's shared app-server daemon carry the env of
  /// whichever terminal started it; every Codex command must skip there.
  @Test func everyCodexCommandStartsWithDaemonGuard() throws {
    let groups = try CodexHookSettings.progressHookGroupsByEvent()
      .merging(try CodexHookSettings.notificationHookGroupsByEvent()) { $0 + $1 }
    let commands = groups.values.flatMap { $0 }
      .flatMap { $0.objectValue?["hooks"]?.arrayValue ?? [] }
      .compactMap { $0.objectValue?["command"]?.stringValue }
    #expect(!commands.isEmpty)
    for command in commands {
      #expect(command.hasPrefix(CodexHookSettings.daemonGuard))
    }
  }

  @Test func unguardedCommandsArePrunedOnReinstall() {
    #expect(CodexHookSettings.historicalProgressCommands.contains(AgentHookSettingsCommand.busyCommand(active: true)))
    #expect(CodexHookSettings.historicalProgressCommands.contains(AgentHookSettingsCommand.busyCommand(active: false)))
    #expect(
      CodexHookSettings.historicalNotificationCommands.contains(
        AgentHookSettingsCommand.notificationCommand(agent: "codex")
      )
    )
  }
}
