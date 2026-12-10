import Foundation

/// The durable phase of a pull-request review loop.
nonisolated enum ReviewLoopPhase: String, Codable, Hashable, Sendable {
  case reviewing
  case fixing
  /// The reviewer is answering the implementer's pushback or question. The
  /// round stays open; the reply goes back to the implementer.
  case conferring
  case diagnosing
  case needsDecision
  case passed
  case stopped
}

/// State persisted alongside a session while an explicitly armed review loop
/// is running. The dates are intentionally part of the snapshot so a loop can
/// be inspected after relaunch without relying on live terminal state.
nonisolated struct ReviewLoopState: Codable, Hashable, Sendable {
  var reviewerTerminalID: UUID?
  /// The first pull request under review. Kept as its own field so older
  /// snapshots decode; `pullRequestURLs` is the list every prompt reads.
  var pullRequestURL: String?
  /// The other open pull requests the session held when the loop started.
  /// A session with several open PRs is one piece of work in flight, so the
  /// reviewer reads them together instead of only the first one.
  var additionalPullRequestURLs: [String]
  var phase: ReviewLoopPhase
  var round: Int
  var maximumRounds: Int
  /// The commit the next reviewer turn must report. Nil for the first
  /// round, where the PR head is discovered by the reviewer itself. With
  /// several PRs it holds every head, in PR order, comma separated
  /// (`BoardFeature.reviewRevision(heads:)`); the same holds for
  /// `lastReviewedSHA`.
  var expectedReviewSHA: String?
  var lastReviewedSHA: String?
  var lastSummary: String?
  var lastReport: String?
  var lastFindingsFingerprint: String?
  var repeatedFindingsCount: Int
  var convergenceWarning: Bool
  var escalationReason: String?
  /// True when the loop parked while the implementation agent was on a fix
  /// round (its turn ended without a new commit). The round is still open,
  /// so the decision can resume it instead of spending a new one.
  var pausedDuringFix: Bool
  /// Implementation turns in the current fix round that ended without a new
  /// pushed commit. Agents often end a turn while tests or a push still run
  /// in the background, so one quiet turn is not a reason to park the loop.
  var commitlessTurnCount: Int
  /// The implementation agent's final message from its last turn, so a
  /// parked decision can say what the agent is doing instead of guessing.
  var lastAgentMessage: String?
  var startedAt: Date
  var updatedAt: Date

  init(
    reviewerTerminalID: UUID? = nil,
    pullRequestURL: String? = nil,
    additionalPullRequestURLs: [String] = [],
    phase: ReviewLoopPhase = .reviewing,
    round: Int = 1,
    maximumRounds: Int = 5,
    expectedReviewSHA: String? = nil,
    lastReviewedSHA: String? = nil,
    lastSummary: String? = nil,
    lastReport: String? = nil,
    lastFindingsFingerprint: String? = nil,
    repeatedFindingsCount: Int = 0,
    convergenceWarning: Bool = false,
    escalationReason: String? = nil,
    pausedDuringFix: Bool = false,
    commitlessTurnCount: Int = 0,
    lastAgentMessage: String? = nil,
    startedAt: Date = Date(),
    updatedAt: Date = Date()
  ) {
    self.reviewerTerminalID = reviewerTerminalID
    self.pullRequestURL = pullRequestURL
    self.additionalPullRequestURLs = additionalPullRequestURLs
    self.phase = phase
    self.round = round
    self.maximumRounds = maximumRounds
    self.expectedReviewSHA = expectedReviewSHA
    self.lastReviewedSHA = lastReviewedSHA
    self.lastSummary = lastSummary
    self.lastReport = lastReport
    self.lastFindingsFingerprint = lastFindingsFingerprint
    self.repeatedFindingsCount = repeatedFindingsCount
    self.convergenceWarning = convergenceWarning
    self.escalationReason = escalationReason
    self.pausedDuringFix = pausedDuringFix
    self.commitlessTurnCount = commitlessTurnCount
    self.lastAgentMessage = lastAgentMessage
    self.startedAt = startedAt
    self.updatedAt = updatedAt
  }

  enum CodingKeys: String, CodingKey {
    case reviewerTerminalID, pullRequestURL, additionalPullRequestURLs, phase, round, maximumRounds
    case expectedReviewSHA, lastReviewedSHA, lastSummary, lastReport, lastFindingsFingerprint
    case repeatedFindingsCount
    case convergenceWarning, escalationReason, pausedDuringFix, commitlessTurnCount, lastAgentMessage
    case startedAt, updatedAt
  }

  // Persisted types must default every non-identity field when loading an
  // older session snapshot. See docs/agent-guides/persistence.md.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    reviewerTerminalID = try c.decodeIfPresent(UUID.self, forKey: .reviewerTerminalID)
    pullRequestURL = try c.decodeIfPresent(String.self, forKey: .pullRequestURL)
    additionalPullRequestURLs =
      try c.decodeIfPresent([String].self, forKey: .additionalPullRequestURLs) ?? []
    phase = (try? c.decodeIfPresent(ReviewLoopPhase.self, forKey: .phase)) ?? .reviewing
    round = try c.decodeIfPresent(Int.self, forKey: .round) ?? 1
    maximumRounds = try c.decodeIfPresent(Int.self, forKey: .maximumRounds) ?? 5
    expectedReviewSHA = try c.decodeIfPresent(String.self, forKey: .expectedReviewSHA)
    lastReviewedSHA = try c.decodeIfPresent(String.self, forKey: .lastReviewedSHA)
    lastSummary = try c.decodeIfPresent(String.self, forKey: .lastSummary)
    lastReport = try c.decodeIfPresent(String.self, forKey: .lastReport)
    lastFindingsFingerprint = try c.decodeIfPresent(String.self, forKey: .lastFindingsFingerprint)
    repeatedFindingsCount = try c.decodeIfPresent(Int.self, forKey: .repeatedFindingsCount) ?? 0
    convergenceWarning = try c.decodeIfPresent(Bool.self, forKey: .convergenceWarning) ?? false
    escalationReason = try c.decodeIfPresent(String.self, forKey: .escalationReason)
    pausedDuringFix = try c.decodeIfPresent(Bool.self, forKey: .pausedDuringFix) ?? false
    commitlessTurnCount = try c.decodeIfPresent(Int.self, forKey: .commitlessTurnCount) ?? 0
    lastAgentMessage = try c.decodeIfPresent(String.self, forKey: .lastAgentMessage)
    startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt) ?? Date()
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? startedAt
  }
}

extension ReviewLoopState {
  /// Every pull request this loop reviews, first one first.
  nonisolated var pullRequestURLs: [String] {
    (pullRequestURL.map { [$0] } ?? []) + additionalPullRequestURLs
  }

  /// What the prompts call the work under review: the one PR URL, or the
  /// whole list with an instruction to read them as one change.
  nonisolated var reviewSubject: String {
    Self.reviewSubject(for: pullRequestURLs)
  }

  nonisolated static func reviewSubject(for pullRequestURLs: [String]) -> String {
    switch pullRequestURLs.count {
    case 0: return "the current pull request"
    case 1: return pullRequestURLs[0]
    default:
      return "these pull requests together, as one piece of work: "
        + pullRequestURLs.joined(separator: ", ")
    }
  }

  /// A finished or parked loop can be replaced by a fresh one on the same
  /// session: a new round 1 against whatever PRs are open *now*. That is how
  /// a session moves on to a follow-up PR after the first one merged, and how
  /// a loop that ended in a human's hands gets going again once they fixed
  /// what parked it.
  nonisolated var canRestart: Bool {
    switch phase {
    case .passed, .stopped, .needsDecision: true
    case .reviewing, .fixing, .conferring, .diagnosing: false
    }
  }

  /// The findings of the last stored reviewer handoff, whatever its verdict.
  /// Empty when no report is stored or the report does not parse — the
  /// re-review prompt then falls back to the summary alone.
  var lastFindings: [String] {
    lastReport.flatMap(ReviewLoopReportParser.parse)?.findings ?? []
  }

  /// The last stored handoff when it still carries work for the
  /// implementation agent. `blocked` counts: a blocked verdict parks the loop
  /// for a human, but once the human says continue, the findings belong with
  /// the agent, not with another read-only pass over the same commit.
  /// `pass` reports and reports without findings are nil.
  var pendingFixReport: ReviewLoopReport? {
    guard let report = lastReport.flatMap(ReviewLoopReportParser.parse),
      report.verdict != .pass,
      !report.findings.isEmpty
    else { return nil }
    return report
  }

  /// The implementer said something during a fix round that the reviewer has
  /// not seen. True while the round is open (fixing, or paused mid-fix).
  var canAskReviewer: Bool {
    guard let lastAgentMessage, !lastAgentMessage.isEmpty else { return false }
    return phase == .fixing || (phase == .needsDecision && pausedDuringFix)
  }

  /// The ways a parked decision can move the loop forward, primary first.
  /// Diagnose, inspect, and stop are always available and not listed here.
  ///
  /// - A fix round that ended without a commit is still open: resume it, or
  ///   send the agent's pushback to the reviewer. The agent already has the
  ///   findings, so they are never sent twice — a second copy only makes the
  ///   agent repeat its last answer.
  /// - Findings the agent has not seen yet: hand them over.
  /// - Nothing left to fix: run the reviewer again.
  var decisionChoices: [ReviewDecisionChoice] {
    let grant = BoardFeature.reviewLoopMultiRoundGrant
    if pausedDuringFix {
      return canAskReviewer ? [.resumeRound, .askReviewer] : [.resumeRound]
    }
    if pendingFixReport != nil {
      return [.sendFindings(additionalRounds: 1), .sendFindings(additionalRounds: grant)]
    }
    return [.rereview(additionalRounds: 1), .rereview(additionalRounds: grant)]
  }
}

/// One way to answer a parked review decision. Every surface that offers the
/// decision (the stack card, the review pill's popover) renders this list, so
/// they cannot drift apart.
nonisolated enum ReviewDecisionChoice: Hashable, Sendable {
  /// Keep the open fix round going without spending a new one.
  case resumeRound
  /// Send the implementer's last message (pushback, a question) to the
  /// reviewer and route the answer back. The round stays open.
  case askReviewer
  case sendFindings(additionalRounds: Int)
  case rereview(additionalRounds: Int)
}

nonisolated enum ReviewLoopVerdict: String, Codable, Equatable, Sendable {
  case pass
  case changes
  case blocked
}

/// The structured payload emitted by the reviewer. This is deliberately not
/// persisted; `lastReport` stores the original final message for inspection.
nonisolated struct ReviewLoopReport: Codable, Equatable, Sendable {
  let verdict: ReviewLoopVerdict
  let reviewedSHA: String
  let summary: String
  let findings: [String]

  enum CodingKeys: String, CodingKey {
    case verdict
    case reviewedSHA = "reviewed_sha"
    case summary, findings
  }
}

enum ReviewLoopReportParser {
  static let marker = "SUPACOOL_REVIEW_RESULT"
  static let endMarker = "SUPACOOL_REVIEW_RESULT_END"

  /// Extracts a review handoff from a reviewer final message. New reviewers
  /// emit a bounded Markdown block; the original JSON contract remains
  /// supported so persisted and in-flight review loops survive upgrades.
  static func parse(_ message: String) -> ReviewLoopReport? {
    guard let markerRange = message.range(of: marker) else { return nil }
    let suffix = message[markerRange.upperBound...]
    if let markdownReport = parseMarkdown(suffix) {
      return markdownReport
    }
    return parseLegacyJSON(suffix)
  }

  /// Reviewers drift from the requested shape (`Commit:` for
  /// `Reviewed commit:`, `Findings:` for `## Findings`, no summary, `-`
  /// bullets), so headings and labels are matched loosely. The end marker,
  /// a verdict, a commit, and a findings section stay mandatory.
  private static func parseMarkdown(_ suffix: Substring) -> ReviewLoopReport? {
    guard let endRange = suffix.range(of: endMarker) else { return nil }
    let block = String(suffix[..<endRange.lowerBound])
      .replacing("\r\n", with: "\n")
    let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

    guard
      let verdictLine = lines.first(where: { hasPrefix($0, prefix: "Verdict:") }),
      let reviewedSHALine = lines.first(where: { line in
        commitLabels.contains { hasPrefix(line, prefix: $0) }
      }),
      let findingsHeading = lines.firstIndex(where: { sectionHeading($0)?.name == "findings" })
    else { return nil }

    let verdictValue = value(after: "Verdict:", in: verdictLine).lowercased()
    let verdict: ReviewLoopVerdict
    switch verdictValue {
    case "pass", "passed": verdict = .pass
    case "changes", "changes requested": verdict = .changes
    case "blocked": verdict = .blocked
    default: return nil
    }

    let commitLabel = commitLabels.first { hasPrefix(reviewedSHALine, prefix: $0) } ?? ""
    let reviewedSHA = value(after: commitLabel, in: reviewedSHALine)
      .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !reviewedSHA.isEmpty else { return nil }

    var summary = ""
    if let summaryHeading = lines.firstIndex(where: { sectionHeading($0)?.name == "summary" }),
      summaryHeading < findingsHeading,
      let heading = sectionHeading(lines[summaryHeading])
    {
      summary = ([heading.inline] + lines[(summaryHeading + 1)..<findingsHeading])
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var findingLines = Array(lines[(findingsHeading + 1)...])
    if let inline = sectionHeading(lines[findingsHeading])?.inline, !inline.isEmpty {
      findingLines.insert(inline, at: 0)
    }
    let findings = parseFindings(findingLines[...])

    return ReviewLoopReport(
      verdict: verdict,
      reviewedSHA: reviewedSHA,
      summary: summary,
      findings: findings
    )
  }

  private static let commitLabels = ["Reviewed commit:", "Reviewed SHA:", "Commit:"]

  /// `## Summary`, `Summary`, `Summary:` or `Summary: text on the same line`.
  private static func sectionHeading(_ line: String) -> (name: String, inline: String)? {
    let stripped = line.trimmingCharacters(in: .whitespaces)
      .drop(while: { $0 == "#" })
      .trimmingCharacters(in: .whitespaces)
    for name in ["summary", "findings"] {
      guard stripped.lowercased().hasPrefix(name) else { continue }
      let rest = stripped.dropFirst(name.count)
      if rest.isEmpty { return (name, "") }
      if rest.first == ":" {
        return (name, rest.dropFirst().trimmingCharacters(in: .whitespaces))
      }
    }
    return nil
  }

  private static func parseLegacyJSON(_ suffix: Substring) -> ReviewLoopReport? {
    guard let start = suffix.firstIndex(of: "{") else { return nil }
    guard let end = endOfJSONObject(in: suffix, from: start) else { return nil }
    let json = String(suffix[start...end])
    guard let data = json.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(ReviewLoopReport.self, from: data)
  }

  private static func parseFindings(_ lines: ArraySlice<String>) -> [String] {
    var findings: [String] = []
    // A wrapped line continues the finding above it; after a blank line, a
    // non-list line is trailing prose ("CI is green."), not part of a finding.
    var continues = false
    // Multi-PR reviews group findings under `### PR #42` headings. The
    // heading rides along on each finding so the implementer knows its PR.
    var section: String?
    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else {
        continues = false
        continue
      }
      if trimmed.hasPrefix("#") {
        let title = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        section = title.isEmpty ? nil : title
        continues = false
      } else if let finding = listItemValue(trimmed) {
        // "No findings." under one PR's heading says that PR is clean.
        guard !noFindingsValues.contains(finding.lowercased()) else {
          continues = false
          continue
        }
        findings.append(section.map { "\($0): \(finding)" } ?? finding)
        continues = true
      } else if continues, !findings.isEmpty {
        findings[findings.count - 1] += " " + trimmed
      }
    }
    return findings
  }

  private static let noFindingsValues: Set<String> = ["none", "none.", "no findings", "no findings."]

  private static func listItemValue(_ line: String) -> String? {
    if line.hasPrefix("- ") || line.hasPrefix("* ") {
      let value = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
      return value.isEmpty ? nil : value
    }
    guard let period = line.firstIndex(of: "."), period != line.startIndex else { return nil }
    let number = line[..<period]
    guard number.allSatisfy(\.isNumber) else { return nil }
    let valueStart = line.index(after: period)
    let value = line[valueStart...].trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? nil : value
  }

  private static func normalized(_ line: String) -> String {
    line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private static func hasPrefix(_ line: String, prefix: String) -> Bool {
    normalized(line).hasPrefix(prefix.lowercased())
  }

  private static func value(after prefix: String, in line: String) -> String {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let range = trimmed.range(of: prefix, options: [.caseInsensitive, .anchored]) else { return "" }
    return trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func endOfJSONObject(
    in text: Substring,
    from start: Substring.Index
  ) -> Substring.Index? {
    var depth = 0
    var escaped = false
    var inString = false
    var index = start
    while index < text.endIndex {
      let character = text[index]
      if inString {
        if escaped {
          escaped = false
        } else if character == "\\" {
          escaped = true
        } else if character == "\"" {
          inString = false
        }
      } else {
        switch character {
        case "\"": inString = true
        case "{": depth += 1
        case "}":
          depth -= 1
          if depth == 0 { return index }
        default: break
        }
      }
      index = text.index(after: index)
    }
    return nil
  }
}

nonisolated extension AgentSession {
  /// The PRs a review loop would read if it started now: every open, draft,
  /// or not-yet-resolved PR on the session. Merged and closed PRs are done.
  ///
  /// `watchedKeys` are PRs another session owns (`PullRequestOwnership`). A
  /// review loop drives fixes into this session's terminal, so reviewing a PR
  /// it only watches would push a second agent onto someone else's branch —
  /// those stay out of the subject.
  func reviewablePullRequests(excluding watchedKeys: Set<String> = []) -> [SessionReference] {
    references.filter { reference in
      guard case .pullRequest(_, _, _, let state, _) = reference,
        !watchedKeys.contains(reference.dedupeKey)
      else { return false }
      return state == nil || state == .open || state == .draft
    }
  }

  /// `#42, #43` — what the start / restart controls name as their subject.
  func reviewablePullRequestsLabel(excluding watchedKeys: Set<String> = []) -> String {
    reviewablePullRequests(excluding: watchedKeys).map(\.chipLabel).joined(separator: ", ")
  }

  /// A review loop can start (no loop yet) or start over (the loop ended or
  /// is waiting on a human) as long as there is something open to review that
  /// this session owns.
  func canStartReviewLoop(excluding watchedKeys: Set<String> = []) -> Bool {
    agent != nil && !isRemote && (reviewLoop?.canRestart ?? true)
      && !reviewablePullRequests(excluding: watchedKeys).isEmpty
  }

  /// A passed loop has nothing left to say once its PRs all merged, or once
  /// the session moved on to open PRs it never reviewed (one session, a new
  /// PR). The header and card then drop its "Passed" pill.
  func isReviewLoopSpent(excluding watchedKeys: Set<String> = []) -> Bool {
    guard let coverage = passedReviewCoverage(excluding: watchedKeys) else { return false }
    return allPullRequestsMerged || (coverage.open > 0 && coverage.reviewed == 0)
  }

  /// A passed loop covers some, but not all, of the open PRs: show it as a
  /// warning, the new PR still needs a review.
  func isReviewLoopPartial(excluding watchedKeys: Set<String> = []) -> Bool {
    guard let coverage = passedReviewCoverage(excluding: watchedKeys) else { return false }
    return coverage.reviewed > 0 && coverage.reviewed < coverage.open
  }

  /// Open PRs now, and how many of them the passed loop reviewed. Nil when no loop passed.
  private func passedReviewCoverage(excluding watchedKeys: Set<String>) -> (open: Int, reviewed: Int)? {
    guard let loop = reviewLoop, loop.phase == .passed else { return nil }
    let open = BoardFeature.actionablePullRequestURLs(in: self, excluding: watchedKeys)
    // A loop that recorded no PRs can't tell old work from new: count it as covering all.
    guard !loop.pullRequestURLs.isEmpty else { return (open.count, open.count) }
    let reviewed = Set(loop.pullRequestURLs)
    return (open.count, open.filter(reviewed.contains).count)
  }

  /// True when the session has at least one PR and every one of them merged.
  var allPullRequestsMerged: Bool {
    let states = references.compactMap { reference -> PRState?? in
      guard case .pullRequest(_, _, _, let state, _) = reference else { return nil }
      return state
    }
    return !states.isEmpty && states.allSatisfy { $0 == .merged }
  }
}
