import Foundation
import Testing

@testable import Supacool

@MainActor
struct ReviewLoopTests {
  @Test func stateRoundTrips() throws {
    let reviewerID = UUID()
    let started = Date(timeIntervalSince1970: 1_750_000_000)
    let state = ReviewLoopState(
      reviewerTerminalID: reviewerID,
      pullRequestURL: "https://github.com/acme/widgets/pull/42",
      phase: .needsDecision,
      round: 5,
      maximumRounds: 5,
      expectedReviewSHA: "def456",
      lastReviewedSHA: "abc123",
      lastSummary: "The same boundary keeps failing.",
      lastReport: "SUPACOOL_REVIEW_RESULT {…}",
      repeatedFindingsCount: 3,
      convergenceWarning: true,
      escalationReason: "Repeated findings after the configured round limit.",
      startedAt: started,
      updatedAt: started.addingTimeInterval(60),
    )

    let decoded = try JSONDecoder().decode(
      ReviewLoopState.self,
      from: JSONEncoder().encode(state)
    )
    #expect(decoded == state)
  }

  @Test func missingStateKeysUseSafeDefaults() throws {
    let json = "{}"
    let decoded = try JSONDecoder().decode(ReviewLoopState.self, from: Data(json.utf8))

    #expect(decoded.reviewerTerminalID == nil)
    #expect(decoded.pullRequestURL == nil)
    #expect(decoded.additionalPullRequestURLs == [])
    #expect(decoded.pullRequestURLs == [])
    #expect(decoded.reviewSubject == "the current pull request")
    #expect(decoded.phase == .reviewing)
    #expect(decoded.round == 1)
    #expect(decoded.maximumRounds == 5)
    #expect(decoded.expectedReviewSHA == nil)
    #expect(decoded.lastReviewedSHA == nil)
    #expect(decoded.repeatedFindingsCount == 0)
    #expect(decoded.convergenceWarning == false)
    #expect(decoded.escalationReason == nil)
  }

  @Test func severalPullRequestsBecomeOneReviewSubject() {
    let single = ReviewLoopState(pullRequestURL: "https://github.com/acme/widgets/pull/42")
    #expect(single.reviewSubject == "https://github.com/acme/widgets/pull/42")

    let stacked = ReviewLoopState(
      pullRequestURL: "https://github.com/acme/widgets/pull/42",
      additionalPullRequestURLs: ["https://github.com/acme/widgets/pull/43"]
    )
    #expect(stacked.pullRequestURLs.count == 2)
    #expect(stacked.reviewSubject.hasPrefix("these pull requests together"))
    #expect(stacked.reviewSubject.contains("pull/42, https://github.com/acme/widgets/pull/43"))
  }

  @Test func onlyAFinishedOrParkedLoopCanRestart() {
    #expect(ReviewLoopState(phase: .passed).canRestart)
    #expect(ReviewLoopState(phase: .stopped).canRestart)
    #expect(ReviewLoopState(phase: .needsDecision).canRestart)
    #expect(!ReviewLoopState(phase: .reviewing).canRestart)
    #expect(!ReviewLoopState(phase: .fixing).canRestart)
    #expect(!ReviewLoopState(phase: .conferring).canRestart)
    #expect(!ReviewLoopState(phase: .diagnosing).canRestart)
  }

  @Test func passedPillHidesOnceEveryPullRequestMerged() {
    func session(_ phase: ReviewLoopPhase, _ states: [PRState?]) -> AgentSession {
      AgentSession(
        repositoryID: "/tmp/repo",
        worktreeID: "/tmp/repo",
        agent: .claude,
        initialPrompt: "Fix",
        displayName: "Fix",
        reviewLoop: ReviewLoopState(phase: phase),
        references: states.enumerated().map { index, state in
          .pullRequest(owner: "acme", repo: "widgets", number: 40 + index, state: state, title: nil)
        }
      )
    }
    #expect(session(.passed, [.merged, .merged]).isReviewLoopSpent())
    #expect(!session(.passed, [.merged, .open]).isReviewLoopSpent())
    #expect(!session(.passed, [.merged, nil]).isReviewLoopSpent())
    #expect(!session(.passed, [.merged, .closed]).isReviewLoopSpent())
    #expect(!session(.passed, []).isReviewLoopSpent())
    #expect(!session(.stopped, [.merged]).isReviewLoopSpent())
  }

  @Test func passedPillTracksWhichOpenPullRequestsItReviewed() {
    func session(reviewed: [Int], open: [Int]) -> AgentSession {
      let url = { (number: Int) in "https://github.com/acme/widgets/pull/\(number)" }
      return AgentSession(
        repositoryID: "/tmp/repo",
        worktreeID: "/tmp/repo",
        agent: .claude,
        initialPrompt: "Fix",
        displayName: "Fix",
        reviewLoop: ReviewLoopState(
          pullRequestURL: reviewed.first.map(url),
          additionalPullRequestURLs: reviewed.dropFirst().map(url),
          phase: .passed
        ),
        references: [.pullRequest(owner: "acme", repo: "widgets", number: 1, state: .merged, title: nil)]
          + open.map { .pullRequest(owner: "acme", repo: "widgets", number: $0, state: .open, title: nil) }
      )
    }
    // Only a new PR is open: the old "Passed" is about other work.
    #expect(session(reviewed: [1], open: [2]).isReviewLoopSpent())
    #expect(!session(reviewed: [1], open: [2]).isReviewLoopPartial())
    // One reviewed, one new: yellow.
    #expect(!session(reviewed: [2], open: [2, 3]).isReviewLoopSpent())
    #expect(session(reviewed: [2], open: [2, 3]).isReviewLoopPartial())
    // Every open PR reviewed: plain green.
    #expect(!session(reviewed: [2, 3], open: [2, 3]).isReviewLoopSpent())
    #expect(!session(reviewed: [2, 3], open: [2, 3]).isReviewLoopPartial())
  }

  @Test func reportParserExtractsPayloadFromFinalMessage() {
    let report = ReviewLoopReportParser.parse(
      "I finished the review.\nSUPACOOL_REVIEW_RESULT\n" + "{\"verdict\":\"changes\",\"reviewed_sha\":\"abc123\","
        + "\"summary\":\"Needs a guard.\",\"findings\":[\"Missing guard\"]}"
    )

    #expect(
      report
        == ReviewLoopReport(
          verdict: .changes,
          reviewedSHA: "abc123",
          summary: "Needs a guard.",
          findings: ["Missing guard"],
        ))
  }

  @Test func reportParserExtractsHumanReadableMarkdownHandoff() {
    let report = ReviewLoopReportParser.parse(
      """
      SUPACOOL_REVIEW_RESULT
      # Review handoff — copy this entire block

      Verdict: changes
      Reviewed commit: `abc123`

      ## Summary

      Two correctness issues remain.

      ## Findings

      1. Guard the empty response before indexing.
      2. Preserve the existing value
         when decoding an older snapshot.
      SUPACOOL_REVIEW_RESULT_END
      """
    )

    #expect(
      report
        == ReviewLoopReport(
          verdict: .changes,
          reviewedSHA: "abc123",
          summary: "Two correctness issues remain.",
          findings: [
            "Guard the empty response before indexing.",
            "Preserve the existing value when decoding an older snapshot.",
          ],
        ))
  }

  @Test func reportParserAcceptsDriftedReviewerFormats() {
    // Verbatim shape of two real Codex handoffs the strict parser rejected.
    let report = ReviewLoopReportParser.parse(
      """
      SUPACOOL_REVIEW_RESULT_START
      Verdict: changes
      PR: #5521
      Commit: faba198e0b874021c5348fa66b3d907482a00a2b

      Findings:

      1. [P1] Restored imported runs lose their solved state.
      - [P2] Reload coverage is missing.

      CI is green. Only the exact PR commit above was reviewed.
      SUPACOOL_REVIEW_RESULT_END
      """
    )

    #expect(
      report
        == ReviewLoopReport(
          verdict: .changes,
          reviewedSHA: "faba198e0b874021c5348fa66b3d907482a00a2b",
          summary: "",
          findings: [
            "[P1] Restored imported runs lose their solved state.",
            "[P2] Reload coverage is missing.",
          ],
        ))
  }

  @Test func reportParserReadsAnInlineSummary() {
    let report = ReviewLoopReportParser.parse(
      """
      SUPACOOL_REVIEW_RESULT
      Verdict: pass
      Reviewed commit: `def456`
      Summary: Ready to merge.
      Findings: none
      SUPACOOL_REVIEW_RESULT_END
      """
    )

    #expect(report?.verdict == .pass)
    #expect(report?.summary == "Ready to merge.")
    #expect(report?.findings == [])
  }

  @Test func reportParserTagsFindingsWithTheirPullRequestSection() {
    let report = ReviewLoopReportParser.parse(
      """
      SUPACOOL_REVIEW_RESULT
      Verdict: changes
      Reviewed commit: `abc123`

      ## Summary
      The backend PR is clean; the client PR drops a field.

      ## Findings
      ### PR #42
      1. No findings.

      ### PR #43
      1. [P0] The client drops `ownerID`
         on decode.
      2. [P2] Rename the helper.
      SUPACOOL_REVIEW_RESULT_END
      """
    )

    #expect(
      report?.findings == [
        "PR #43: [P0] The client drops `ownerID` on decode.",
        "PR #43: [P2] Rename the helper.",
      ])
  }

  @Test func reviewerPromptListsEachPullRequestWithItsOwnSection() {
    let prompt = BoardFeature.reviewerPrompt(
      pullRequestURLs: [
        "https://github.com/acme/widgets/pull/42",
        "https://github.com/acme/widgets/pull/43",
      ],
      expectedSHA: "abc123",
      round: 1,
      maximumRounds: 5,
      previousSummary: nil
    )

    #expect(prompt.contains("- https://github.com/acme/widgets/pull/42\n- https://github.com/acme/widgets/pull/43"))
    #expect(prompt.contains("### PR #42"))
    #expect(prompt.contains("### PR #43"))
    #expect(prompt.contains("[P0]"))
  }

  @Test func reviewerPromptForOnePullRequestHasNoSections() {
    let prompt = BoardFeature.reviewerPrompt(
      pullRequestURLs: ["https://github.com/acme/widgets/pull/42"],
      expectedSHA: "abc123",
      round: 2,
      maximumRounds: 5,
      previousSummary: nil
    )

    #expect(prompt.contains("- https://github.com/acme/widgets/pull/42"))
    #expect(prompt.contains("round 2 of 5"))
    #expect(!prompt.contains("### PR"))
  }

  @Test func reportParserTreatsNoFindingsAsAnEmptyList() {
    let report = ReviewLoopReportParser.parse(
      """
      SUPACOOL_REVIEW_RESULT
      # Review handoff — copy this entire block
      Verdict: pass
      Reviewed commit: `def456`
      ## Summary
      Ready to merge.
      ## Findings
      1. No findings.
      SUPACOOL_REVIEW_RESULT_END
      """
    )

    #expect(report?.verdict == .pass)
    #expect(report?.findings == [])
  }

  @Test func reportParserHandlesNestedJSONAndCodeFence() {
    let report = ReviewLoopReportParser.parse(
      "SUPACOOL_REVIEW_RESULT ```json\n" + "{\"verdict\":\"pass\",\"reviewed_sha\":\"def456\","
        + "\"summary\":\"Looks good.\",\"findings\":[]}\n``` trailing text"
    )

    #expect(report?.verdict == .pass)
    #expect(report?.reviewedSHA == "def456")
    #expect(report?.findings.isEmpty == true)
  }

  @Test func malformedOrMissingReportsReturnNil() {
    #expect(ReviewLoopReportParser.parse("No marker here") == nil)
    #expect(ReviewLoopReportParser.parse("SUPACOOL_REVIEW_RESULT {not json}") == nil)
    #expect(ReviewLoopReportParser.parse("SUPACOOL_REVIEW_RESULT {\"verdict\":\"pass\"") == nil)
    #expect(
      ReviewLoopReportParser.parse(
        "SUPACOOL_REVIEW_RESULT\nVerdict: pass\nReviewed commit: abc123\n## Summary\nDone\n## Findings\n1. None."
      ) == nil
    )
    #expect(
      ReviewLoopReportParser.parse(
        "SUPACOOL_REVIEW_RESULT {\"verdict\":\"unknown\",\"reviewed_sha\":\"x\",\"summary\":\"x\",\"findings\":[]}"
      ) == nil
    )
  }
}
