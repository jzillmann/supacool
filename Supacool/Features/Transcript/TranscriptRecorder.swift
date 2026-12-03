import Foundation

private nonisolated let recorderLogger = SupaLogger("Supacool.TranscriptRecorder")

/// Per-session transcript capture. Owned as a shared `@MainActor` singleton so
/// callers from views / reducers / the terminal manager all write through a
/// single entry point. File I/O runs on a dedicated serial queue so the main
/// actor never blocks on disk.
///
/// Storage: one JSONL file per session at
/// `~/Library/Application Support/io.morethan.supacool/transcripts/<tab-uuid>.jsonl`.
/// One line = one `TranscriptEntry`. Append-only. Files no session uses any
/// more are deleted at launch once they go stale (`TranscriptStoreClient`).
///
/// This recorder is deliberately ignorant of agent type. For Claude sessions
/// there's a richer native transcript at `~/.claude/projects/.../...jsonl`,
/// but this file is the unified, agent-agnostic view that reference scanning
/// can use for Codex/raw terminal text.
///
/// Not `@Observable` — nothing in the UI reads its state; it's a background
/// sink. Keeping it a plain class also avoids the `lazy`-vs-macro clash the
/// Observation macro generates.
@MainActor
final class TranscriptRecorder {
  static let shared = TranscriptRecorder()

  private let fileManager = FileManager.default

  /// Mutable state accessed exclusively on `writeQueue`. Moving `lastOutputByTab`,
  /// `TranscriptDelta.compute`, input coalescing, and `DispatchQueue` dispatch
  /// into a `nonisolated` type keeps multi-MB scrollback diffs off `@MainActor`,
  /// collapses rapid keystrokes into batched writes, and prevents Swift 6 from
  /// attaching `@MainActor` queue assertions to `DispatchWorkItem` handlers.
  private nonisolated final class WriterState: @unchecked Sendable {
    let queue = DispatchQueue(label: "io.morethan.supacool.transcript", qos: .utility)
    let encoder: JSONEncoder = {
      let e = JSONEncoder()
      e.dateEncodingStrategy = .iso8601
      // JSONL — one object per line, no pretty-print newlines inside.
      e.outputFormatting = [.withoutEscapingSlashes]
      return e
    }()
    var lastOutputByTab: [UUID: String] = [:]
    var pendingInputByTab: [UUID: (url: URL, text: String, at: Date)] = [:]
    var pendingFlushWorkItems: [UUID: DispatchWorkItem] = [:]

    func enqueueInput(tabUUID: UUID, url: URL, text: String, at now: Date) {
      let flushImmediately = text.contains("\r") || text.contains("\n")
      queue.async {
        if var existing = self.pendingInputByTab[tabUUID] {
          existing.text += text
          self.pendingInputByTab[tabUUID] = existing
        } else {
          self.pendingInputByTab[tabUUID] = (url: url, text: text, at: now)
        }
        if flushImmediately {
          self.flushPendingInput(for: tabUUID)
          return
        }
        if self.pendingFlushWorkItems[tabUUID] == nil {
          let work = DispatchWorkItem {
            self.flushPendingInput(for: tabUUID)
          }
          self.pendingFlushWorkItems[tabUUID] = work
          self.queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
        }
      }
    }

    func enqueueSnapshotOutput(tabUUID: UUID, url: URL, fullText: String, at now: Date) {
      queue.async {
        self.flushPendingInput(for: tabUUID)
        let previous = self.lastOutputByTab[tabUUID] ?? ""
        let delta = TranscriptDelta.compute(previous: previous, next: fullText)
        // Skip writing if nothing new — busy→idle edges can fire with no visible
        // change (e.g. agent cleared the screen and redrew identical content).
        guard !delta.isEmpty else { return }
        self.lastOutputByTab[tabUUID] = fullText
        self.appendLine(
          entry: .outputTurn(fullText: "", delta: delta, at: now),
          to: url,
          tabUUID: tabUUID
        )
      }
    }

    func enqueueForget(tabUUID: UUID) {
      queue.async {
        self.flushPendingInput(for: tabUUID)
        self.lastOutputByTab.removeValue(forKey: tabUUID)
      }
    }

    func enqueueEvent(tabUUID: UUID, url: URL, entry: TranscriptEntry) {
      queue.async {
        self.flushPendingInput(for: tabUUID)
        self.appendLine(entry: entry, to: url, tabUUID: tabUUID)
      }
    }

    func appendLine(entry: TranscriptEntry, to url: URL, tabUUID: UUID) {
      do {
        var line = try encoder.encode(entry)
        line.append(0x0A)  // newline
        if FileManager.default.fileExists(atPath: url.path) {
          let handle = try FileHandle(forWritingTo: url)
          defer { try? handle.close() }
          try handle.seekToEnd()
          try handle.write(contentsOf: line)
        } else {
          try line.write(to: url, options: .atomic)
        }
      } catch {
        recorderLogger.warning("Transcript write failed for tab \(tabUUID): \(error)")
      }
    }

    func flushPendingInput(for tabUUID: UUID) {
      pendingFlushWorkItems.removeValue(forKey: tabUUID)?.cancel()
      guard let pending = pendingInputByTab.removeValue(forKey: tabUUID),
        !pending.text.isEmpty
      else { return }
      appendLine(entry: .input(text: pending.text, at: pending.at), to: pending.url, tabUUID: tabUUID)
    }
  }

  private let writerState = WriterState()

  /// Resolved transcripts directory, lazily created on first use.
  private lazy var transcriptsDirectory: URL? = {
    guard
      let base = try? fileManager.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
      )
    else {
      recorderLogger.warning("Could not resolve applicationSupportDirectory; transcripts disabled")
      return nil
    }
    let dir = base
      .appending(path: "io.morethan.supacool", directoryHint: .isDirectory)
      .appending(path: "transcripts", directoryHint: .isDirectory)
    do {
      try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
    } catch {
      recorderLogger.warning("Failed to create transcripts dir at \(dir.path): \(error)")
      return nil
    }
    return dir
  }()

  private init() {}

  /// Append one input chunk. Caller guarantees this is safe to log (i.e. we
  /// are NOT inside a secure-input prompt — that gating lives at the call
  /// site so this recorder stays oblivious to Ghostty state).
  ///
  /// Rapid single-character typing is coalesced on `writeQueue` for 250 ms
  /// (and flushed immediately on newline/Enter or any non-input event) so
  /// typing does not open/seek/write/close a file on every keystroke.
  func appendInput(tabID: TerminalTabID, text: String, at now: Date = Date()) {
    guard !text.isEmpty, let url = transcriptURL(tabID: tabID) else { return }
    writerState.enqueueInput(tabUUID: tabID.rawValue, url: url, text: text, at: now)
  }

  /// Record the terminal surface at an idle boundary. `fullText` is the
  /// entire scrollback + visible content as returned by
  /// `ghostty_surface_read_text` with `GHOSTTY_POINT_SURFACE`. The delta is
  /// computed off-main on `writeQueue` so multi-MB scrollbacks never hitch
  /// the UI thread.
  func snapshotOutput(tabID: TerminalTabID, fullText: String, at now: Date = Date()) {
    guard let url = transcriptURL(tabID: tabID) else { return }
    writerState.enqueueSnapshotOutput(tabUUID: tabID.rawValue, url: url, fullText: fullText, at: now)
  }

  /// Forget a session — called when the user deletes a session card. Clears
  /// the in-memory delta state; the JSONL file on disk stays until the
  /// launch sweep finds it stale.
  func forget(tabID: TerminalTabID) {
    writerState.enqueueForget(tabUUID: tabID.rawValue)
  }

  /// Append a structured event (hook payload, state transition, session
  /// lifecycle, auto-observer decision, background inference call). Thin
  /// wrapper over the shared serial-queue writer so every caller with a
  /// `TerminalTabID` can record into the same per-session JSONL.
  ///
  /// Input and output turns have their own typed entry points
  /// (`appendInput`, `snapshotOutput`) because they carry bookkeeping
  /// beyond a plain write. Everything else comes through here.
  func append(event: TranscriptEntry, tabID: TerminalTabID) {
    enqueueWrite(tabID: tabID, entry: event)
  }

  /// Absolute path to the transcript file for a given tab. Exposed so a
  /// future "Open transcript" UI affordance can reveal it in Finder.
  func transcriptURL(tabID: TerminalTabID) -> URL? {
    transcriptsDirectory?
      .appending(path: "\(tabID.rawValue.uuidString).jsonl", directoryHint: .notDirectory)
  }

  // MARK: - Private

  private func enqueueWrite(tabID: TerminalTabID, entry: TranscriptEntry) {
    guard let url = transcriptURL(tabID: tabID) else { return }
    writerState.enqueueEvent(tabUUID: tabID.rawValue, url: url, entry: entry)
  }
}
