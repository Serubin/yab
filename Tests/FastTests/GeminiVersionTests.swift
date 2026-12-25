import Testing
@testable import Fast

struct GeminiVersionTests {
    @Test func anAntigravityFromBeforeACPIsTooOld() {
        #expect(AgentSetupModel.geminiVersion("1.0.16\n") == [1, 0, 16])
        #expect(AgentSetupModel.geminiVersion("agy version 1.5.31 (abc)") == [1, 5, 31])
        #expect(AgentSetupModel.geminiVersion("no version here") == nil)
        #expect(AgentSetupModel.tooOld([1, 0, 16]))
        #expect(AgentSetupModel.tooOld([1, 3, 9]))
        #expect(!AgentSetupModel.tooOld([1, 4, 0]))
        #expect(!AgentSetupModel.tooOld([1, 4]))
        #expect(!AgentSetupModel.tooOld([1, 5, 31]))
        #expect(!AgentSetupModel.tooOld([2]))
        #expect(AgentSetupModel.outdated([1, 0, 16]).contains("1.0.16"))
    }
}
