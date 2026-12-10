import Testing
@testable import Tachikoma

@Suite("LM Studio channel tags")
struct LMStudioChannelTagTests {
    @Test
    func `a tag after a non-BMP character is removed from the answer`() {
        let parsed = LocalModelResponseParser.parseChanneledResponse(
            "👍<thinking>secret</thinking> answer",
        )
        #expect(parsed[.thinking] == "secret")
        #expect(parsed[.final]?.contains("<thinking>") == false)
        #expect(parsed[.final]?.contains("answer") == true)
    }
}
