import Darwin
import Foundation

private nonisolated let socketLogger = SupaLogger("AgentHookSocket")

/// Lightweight Unix domain socket server that receives agent hook
/// messages from `nc -U`.
///
/// Two message formats are supported:
/// - **Busy flag**: `<worktreeID> <tabID> <surfaceID> <0|1> [<pid>]\n`
///   The 5th field is the agent process PID (`$PPID` from the hook
///   shell). Pre-upgrade clients omit it; parsing tolerates both
///   shapes for backwards compatibility.
/// - **Notification**: `<worktreeID> <tabID> <surfaceID> <agent>\n<JSON payload>\n`
@MainActor
final class AgentHookSocketServer {
  private(set) var socketPath: String?

  private var readSource: DispatchSourceRead?
  private let acceptQueue = DispatchQueue(
    label: "io.morethan.supacool.agentHookSocket",
    qos: .userInitiated
  )
  /// (worktreeID, tabID, surfaceID, active, pid).
  /// `pid` is `nil` when the hook was installed before the `$PPID`
  /// extension; those clients omit the 5th field.
  var onBusy: ((String, UUID, UUID, Bool, Int32?) -> Void)?
  /// (worktreeID, tabID, surfaceID, notification).
  var onNotification: ((String, UUID, UUID, AgentHookNotification) -> Void)?

  init() {
    let uid = getuid()
    let pid = ProcessInfo.processInfo.processIdentifier
    let directory = "/tmp/supacool-\(uid)"
    let path = "\(directory)/pid-\(pid)"

    do {
      try FileManager.default.createDirectory(
        atPath: directory,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
    } catch {
      socketLogger.warning("Failed to create socket directory: \(error)")
      return
    }

    Self.pruneStaleSocketFiles(in: directory)
    unlink(path)
    guard startListening(path: path) else { return }
    socketPath = path
  }

  #if DEBUG
    init(testingSocketPath path: String = "/tmp/supacool-test-\(UUID().uuidString)") {
      socketPath = path
    }
  #endif

  /// Removes socket files left behind by processes that are no longer running.
  private nonisolated static func pruneStaleSocketFiles(in directory: String) {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(atPath: directory)
    else { return }
    for entry in entries {
      guard entry.hasPrefix("pid-"),
        let pid = Int32(entry.dropFirst(4))
      else { continue }
      // kill(pid, 0) returns 0 if the process exists.
      guard kill(pid, 0) != 0 else { continue }
      let stalePath = "\(directory)/\(entry)"
      unlink(stalePath)
      socketLogger.info("Pruned stale socket: \(entry)")
    }
  }

  deinit {
    readSource?.cancel()
    if let socketPath {
      unlink(socketPath)
    }
  }

  func shutdown() {
    readSource?.cancel()
    readSource = nil
    if let socketPath {
      unlink(socketPath)
    }
    socketPath = nil
  }

  // MARK: - Socket lifecycle.

  @discardableResult
  private func startListening(path: String) -> Bool {
    let socketFD = Self.createSocket(path: path)
    guard socketFD >= 0 else { return false }

    let source = Self.makeReadSource(
      socketFD: socketFD,
      queue: acceptQueue
    ) { [weak self] message in
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          switch message {
          case .busy(let worktreeID, let tabID, let surfaceID, let active, let pid):
            self?.onBusy?(worktreeID, tabID, surfaceID, active, pid)
          case .notification(let worktreeID, let tabID, let surfaceID, let notification):
            self?.onNotification?(worktreeID, tabID, surfaceID, notification)
          }
        }
      }
    }
    readSource = source
    source.resume()
    socketLogger.info("Listening on \(path)")
    return true
  }

  /// Creates the `DispatchSourceRead` in a `nonisolated` context so its event
  /// and cancel handlers never inherit `@MainActor` isolation (under Swift 6
  /// default MainActor isolation, a handler created inside a `@MainActor`
  /// method asserts `dispatch_assert_queue(main)` and traps on `acceptQueue`).
  private nonisolated static func makeReadSource(
    socketFD: Int32,
    queue: DispatchQueue,
    onMessage: @escaping @Sendable (Message) -> Void
  ) -> DispatchSourceRead {
    // Non-blocking listening socket so the DispatchSource read handler can
    // drain every queued client connection without blocking or polling.
    let flags = fcntl(socketFD, F_GETFL, 0)
    if flags >= 0 {
      _ = fcntl(socketFD, F_SETFL, flags | O_NONBLOCK)
    }

    let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
    source.setEventHandler {
      while true {
        switch acceptNext(socketFD: socketFD) {
        case .noMoreConnections:
          return
        case .malformed:
          continue
        case .message(let message):
          onMessage(message)
        }
      }
    }
    source.setCancelHandler {
      close(socketFD)
    }
    return source
  }

  // MARK: - Socket creation (nonisolated).

  private nonisolated static func createSocket(path: String) -> Int32 {
    let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard socketFD >= 0 else {
      socketLogger.warning("socket() failed: \(String(cString: strerror(errno)))")
      return -1
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = path.utf8CString
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
      socketLogger.warning("Socket path too long: \(path)")
      close(socketFD)
      return -1
    }
    _ = withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
      pathBytes.withUnsafeBufferPointer { buffer in
        memcpy(sunPath, buffer.baseAddress!, buffer.count)
      }
    }

    let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count)
    let bindResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
        bind(socketFD, sockaddrPtr, addrLen)
      }
    }
    guard bindResult == 0 else {
      socketLogger.warning("bind() failed: \(String(cString: strerror(errno)))")
      close(socketFD)
      return -1
    }

    guard listen(socketFD, 8) == 0 else {
      socketLogger.warning("listen() failed: \(String(cString: strerror(errno)))")
      close(socketFD)
      return -1
    }

    return socketFD
  }

  // MARK: - Connection handling (nonisolated).

  /// Maximum payload size (64 KB) to prevent unbounded memory growth.
  private nonisolated static let maxPayloadSize = 65_536

  nonisolated enum Message: Sendable {
    case busy(worktreeID: String, tabID: UUID, surfaceID: UUID, active: Bool, pid: Int32?)
    case notification(worktreeID: String, tabID: UUID, surfaceID: UUID, notification: AgentHookNotification)
  }

  private nonisolated enum AcceptResult: Sendable {
    case noMoreConnections
    case malformed
    case message(Message)
  }

  private nonisolated static func acceptNext(socketFD: Int32) -> AcceptResult {
    let clientFD = accept(socketFD, nil, nil)
    guard clientFD >= 0 else {
      let err = errno
      if err != EAGAIN, err != EWOULDBLOCK {
        socketLogger.warning("accept() failed: \(String(cString: strerror(err)))")
      }
      return .noMoreConnections
    }
    defer { close(clientFD) }

    // On macOS/BSD, accepted FDs inherit O_NONBLOCK from the listening socket.
    // Clear it so `readPayload` blocks briefly until the short hook payload EOFs
    // (bounded by a 2-second receive timeout so a stalled peer can't wedge the queue).
    let clientFlags = fcntl(clientFD, F_GETFL, 0)
    if clientFlags >= 0 && (clientFlags & O_NONBLOCK) != 0 {
      _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
    }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(
      clientFD,
      SOL_SOCKET,
      SO_RCVTIMEO,
      &timeout,
      socklen_t(MemoryLayout<timeval>.size)
    )

    guard let data = readPayload(from: clientFD), let message = parse(data: data) else {
      return .malformed
    }
    return .message(message)
  }

  nonisolated static func readPayload(
    from clientFD: Int32,
    readChunk: (Int32, UnsafeMutableBufferPointer<UInt8>) -> Int = { fileDescriptor, buffer in
      guard let baseAddress = buffer.baseAddress else { return 0 }
      return Darwin.read(fileDescriptor, baseAddress, buffer.count)
    }
  ) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let bytesRead = buffer.withUnsafeMutableBufferPointer { buffer in
        readChunk(clientFD, buffer)
      }
      if bytesRead < 0 {
        let err = errno
        socketLogger.warning("read() failed (\(err)): \(String(cString: strerror(err)))")
        return nil
      }
      if bytesRead == 0 { return data }
      data.append(contentsOf: buffer.prefix(bytesRead))
      if data.count > maxPayloadSize {
        socketLogger.warning("Payload exceeded \(maxPayloadSize) bytes, dropping connection")
        return nil
      }
    }
  }

  nonisolated static func parse(data: Data) -> Message? {
    guard let rawString = String(data: data, encoding: .utf8) else {
      socketLogger.warning("Dropped non-UTF8 hook payload (\(data.count) bytes)")
      return nil
    }

    let raw = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else {
      socketLogger.debug("Dropped empty hook payload")
      return nil
    }

    // Format: worktreeID tabID surfaceID <flag|agent> [<pid>].
    // Single line with 4–5 fields → busy flag (5th is agent PID).
    // Multiple lines → notification (4th field is agent, rest is JSON).
    let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
    // Busy (single line) may carry a 5th PID field, so allow up to 4
    // splits on the header. Notifications stop at 3 splits — the 4th
    // field is a single token (agent name).
    let isBusy = lines.count == 1
    let headerParts = lines[0].split(separator: " ", maxSplits: isBusy ? 4 : 3)
    guard
      headerParts.count >= 3,
      let tabID = UUID(uuidString: String(headerParts[1])),
      let surfaceID = UUID(uuidString: String(headerParts[2]))
    else {
      socketLogger.warning("Malformed header: \(lines[0])")
      return nil
    }

    let worktreeID = String(headerParts[0])

    if isBusy, headerParts.count == 4 || headerParts.count == 5 {
      let active = String(headerParts[3]) != "0"
      let pid: Int32? = headerParts.count == 5 ? Int32(String(headerParts[4])) : nil
      return .busy(
        worktreeID: worktreeID,
        tabID: tabID,
        surfaceID: surfaceID,
        active: active,
        pid: pid
      )
    }

    // Multiple lines → notification. Fourth header field is the agent name.
    // Agent is a raw string intentionally — left open for custom agents
    // since the socket is already listening and anyone can send messages.
    let agent = headerParts.count >= 4 ? String(headerParts[3]) : "unknown"
    let jsonPayload = lines.dropFirst().joined(separator: "\n")

    guard let jsonData = jsonPayload.data(using: .utf8) else {
      socketLogger.warning("Invalid notification payload encoding")
      return nil
    }

    guard let notification = parseNotification(agent: agent, data: jsonData) else {
      return nil
    }
    return .notification(
      worktreeID: worktreeID,
      tabID: tabID,
      surfaceID: surfaceID,
      notification: notification
    )
  }

  private nonisolated static func parseNotification(
    agent: String,
    data: Data
  ) -> AgentHookNotification? {
    guard let payload = try? JSONDecoder().decode(AgentHookPayload.self, from: data) else {
      let preview = String(data: data.prefix(200), encoding: .utf8) ?? "<non-UTF8>"
      socketLogger.warning("Failed to decode \(agent) notification payload: \(preview)")
      return nil
    }

    let body = payload.message ?? payload.lastAssistantMessage
      ?? payload.transcriptPath.flatMap(lastAntigravityModelMessage(transcriptPath:))
    return AgentHookNotification(
      agent: agent,
      event: payload.hookEventName ?? payload.hookEventNameCamel ?? "unknown",
      title: payload.title,
      body: body,
      sessionID: payload.sessionId ?? payload.conversationId
    )
  }

  /// agy's `Stop` payload carries no final message, only its transcript path.
  /// The last MODEL step with text is the turn's final message.
  nonisolated static func lastAntigravityModelMessage(transcriptPath: String) -> String? {
    // The path arrives over the socket: only ever read agy transcripts.
    guard transcriptPath.contains("/.gemini/"), transcriptPath.hasSuffix(".jsonl"),
      let handle = FileHandle(forReadingAtPath: transcriptPath)
    else { return nil }
    defer { try? handle.close() }
    // shortcut: reads the last 256 KB only; a final message longer than that is dropped.
    let tailBytes: UInt64 = 256 * 1024
    guard let size = try? handle.seekToEnd() else { return nil }
    try? handle.seek(toOffset: size > tailBytes ? size - tailBytes : 0)
    guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
    struct Step: Decodable {
      let source: String?
      let content: String?
    }
    for line in text.split(separator: "\n").reversed() {
      guard let step = try? JSONDecoder().decode(Step.self, from: Data(line.utf8)),
        step.source == "MODEL", let content = step.content, !content.isEmpty
      else { continue }
      return content
    }
    return nil
  }
}

/// Parsed notification from a coding agent hook event.
nonisolated struct AgentHookNotification: Equatable, Sendable {
  let agent: String
  let event: String
  let title: String?
  let body: String?
  /// Agent-native session identifier (Claude Code's `session_id`, Codex's
  /// equivalent). Used to auto-resume sessions across app relaunches.
  let sessionID: String?
}

/// Raw JSON payload from a coding agent hook event.
private nonisolated struct AgentHookPayload: Decodable {
  let hookEventName: String?
  let title: String?
  let message: String?
  let lastAssistantMessage: String?
  let sessionId: String?
  // Antigravity (agy) sends camelCase keys and no final message.
  let hookEventNameCamel: String?
  let conversationId: String?
  let transcriptPath: String?

  enum CodingKeys: String, CodingKey {
    case hookEventName = "hook_event_name"
    case title
    case message
    case lastAssistantMessage = "last_assistant_message"
    case sessionId = "session_id"
    case hookEventNameCamel = "hookEventName"
    case conversationId
    case transcriptPath
  }
}
