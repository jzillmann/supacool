import Testing

@testable import Supacool

struct AgentModelCatalogTests {
  @Test func parsesIdColumnAndSkipsBanner() {
    let stdout = """
      Fetching available models...
      gemini-4-neon-high\tGemini 4 Neon (High)
      claude-opus-5-5-low\tClaude Opus 5.5 (Low)

      """
    #expect(AgentModelCatalog.parseAgyModels(stdout) == ["gemini-4-neon-high", "claude-opus-5-5-low"])
  }
}
