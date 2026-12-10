import Testing
@testable import Tachikoma

@Suite("generate tools overload")
struct GenerateToolsForwardTests {
    @Test
    func `a tools call does not return the placeholder string`() async {
        let tools: [AgentTool] = []
        do {
            let text = try await generate("Hi", tools: tools)
            #expect(!text.hasPrefix("Mock response for prompt:"))
        } catch {
            #expect(!String(describing: error).contains("Mock response for prompt:"))
        }
    }
}
