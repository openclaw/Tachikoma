import Foundation
import Testing
@testable import Tachikoma
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct AIMLAPIProviderTests {
    @Test
    func `AI/ML API is a standard provider with its own key and base URL`() {
        let provider = Provider.aimlapi
        #expect(Provider.standardProviders.contains(.aimlapi))
        #expect(provider.identifier == "aimlapi")
        #expect(provider.displayName == "AI/ML API")
        #expect(provider.environmentVariable == "AIMLAPI_API_KEY")
        #expect(provider.alternativeEnvironmentVariables == ["AIML_API_KEY"])
        #expect(provider.defaultBaseURL == "https://api.aimlapi.com/v1")
        #expect(Provider.from(identifier: "AIMLAPI") == .aimlapi)
        #expect(Provider.from(identifier: "aiml-api") == .aimlapi)
    }

    @Test
    func `Model strings with an aimlapi prefix route to AI/ML API`() throws {
        let expected = LanguageModel.aimlapi(modelId: "openai/gpt-5.4-mini")
        #expect(LanguageModel.parse(from: "aimlapi/openai/gpt-5.4-mini") == expected)
        #expect(try ModelSelector.parseModel("aimlapi/openai/gpt-5.4-mini") == expected)
        #expect(expected.providerName == "AI/ML API")
        #expect(expected.description == "AIMLAPI/openai/gpt-5.4-mini")
        #expect(expected.supportsTools)
        // Strings without the prefix keep their existing routing.
        #expect(try ModelSelector.parseModel("meta/llama-4") == .openRouter(modelId: "meta/llama-4"))
    }

    @Test
    func `Factory builds the AI/ML API provider against api.aimlapi.com`() throws {
        let configuration = TachikomaConfiguration(apiKeys: ["aimlapi": "test-key"])
        let provider = try ProviderFactory.createProvider(
            for: .aimlapi(modelId: AIMLAPIProvider.defaultModelId),
            configuration: configuration,
        )
        let aimlapi = try #require(provider as? AIMLAPIProvider)
        #expect(aimlapi.baseURL == "https://api.aimlapi.com/v1")
        #expect(aimlapi.apiKey == "test-key")
        #expect(aimlapi.modelId == "openai/gpt-5.4-mini")
        #expect(aimlapi.capabilities.supportsTools)
        #expect(aimlapi.capabilities.supportsVision)
        #expect(aimlapi.capabilities.supportsStreaming)
    }

    @Test
    func `Missing key fails with the AI/ML API variable name`() {
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        #expect(throws: TachikomaError.self) {
            _ = try AIMLAPIProvider(modelId: AIMLAPIProvider.defaultModelId, configuration: configuration)
        }
    }

    @Test(arguments: [
        "https://evil.example.com/v1",
        "http://api.aimlapi.com/v1",
        "https://api.aimlapi.com.evil.example/v1",
        "https://evil.example/api.aimlapi.com/v1",
        "https://aimlapi.com/v1",
    ])
    func `Key is never attached to a base URL outside api.aimlapi.com`(baseURL: String) {
        let configuration = TachikomaConfiguration(apiKeys: ["aimlapi": "test-key"])
        configuration.setBaseURL(baseURL, for: .aimlapi)
        #expect(throws: TachikomaError.self) {
            _ = try AIMLAPIProvider(modelId: AIMLAPIProvider.defaultModelId, configuration: configuration)
        }
    }

    @Test
    func `Redirects that leave api.aimlapi.com are refused`() throws {
        let sameHost = try URLRequest(url: #require(URL(string: "https://api.aimlapi.com/v1/chat/completions")))
        let otherHost = try URLRequest(url: #require(URL(string: "https://evil.example/v1/chat/completions")))
        let downgraded = try URLRequest(url: #require(URL(string: "http://api.aimlapi.com/v1/chat/completions")))
        #expect(AIMLAPIRedirectGuard.allowedRedirect(sameHost) != nil)
        #expect(AIMLAPIRedirectGuard.allowedRedirect(otherHost) == nil)
        #expect(AIMLAPIRedirectGuard.allowedRedirect(downgraded) == nil)
    }

    @Test
    func `Providers list accepts aimlapi entries only when the key is present`() {
        let withKey = ProviderParser.determineDefaultModel(
            from: "aimlapi/openai/gpt-5.4-mini",
            hasOpenAI: false,
            hasAnthropic: false,
            hasAIMLAPI: true,
            hasOllama: true,
        )
        #expect(withKey == .aimlapi(modelId: "openai/gpt-5.4-mini"))

        let withoutKey = ProviderParser.determineDefaultModel(
            from: "aimlapi/openai/gpt-5.4-mini",
            hasOpenAI: true,
            hasAnthropic: false,
            hasAIMLAPI: false,
        )
        #expect(withoutKey == .openai(.gpt55))
    }

    @Test
    func `An AI/ML API key alone picks AI/ML API before the local Ollama fallback`() {
        let onlyAIMLAPI = ProviderParser.determineDefaultModel(
            from: "",
            hasOpenAI: false,
            hasAnthropic: false,
            hasGoogle: false,
            hasAIMLAPI: true,
        )
        #expect(onlyAIMLAPI == .aimlapi(modelId: "openai/gpt-5.4-mini"))

        let noKeys = ProviderParser.determineDefaultModel(
            from: "",
            hasOpenAI: false,
            hasAnthropic: false,
            hasGoogle: false,
        )
        #expect(noKeys == .ollama(.llama33))
    }

    @Test
    func `Existing provider keys keep their default when an AI/ML API key is added`() {
        let cases: [(LanguageModel, LanguageModel)] = [
            (
                ProviderParser.determineDefaultModel(
                    from: "", hasOpenAI: false, hasAnthropic: true, hasGoogle: false, hasAIMLAPI: true,
                ),
                .anthropic(.opus5),
            ),
            (
                ProviderParser.determineDefaultModel(
                    from: "", hasOpenAI: true, hasAnthropic: false, hasGoogle: false, hasAIMLAPI: true,
                ),
                .openai(.gpt55),
            ),
            (
                ProviderParser.determineDefaultModel(
                    from: "", hasOpenAI: false, hasAnthropic: false, hasGoogle: false, hasKimi: true, hasAIMLAPI: true,
                ),
                .kimi(.k26),
            ),
            (
                ProviderParser.determineDefaultModel(
                    from: "",
                    hasOpenAI: false,
                    hasAnthropic: false,
                    hasGoogle: false,
                    hasAIMLAPI: true,
                    configuredDefault: .grok(.grok43),
                ),
                .grok(.grok43),
            ),
        ]
        for (actual, expected) in cases {
            #expect(actual == expected)
        }
    }
}

@Suite(.serialized)
struct AIMLAPIProviderRequestTests {
    @Test
    func `Chat request goes to api.aimlapi.com with a bearer key`() async throws {
        AIMLAPIFixtureProtocol.reset(redirectTo: nil)
        let provider = try Self.provider()
        let response = try await provider.generateText(request: ProviderRequest(messages: [.user("Hi")]))

        #expect(response.text == "fixture reply")
        let seen = AIMLAPIFixtureProtocol.seen
        #expect(seen.count == 1)
        #expect(seen.first?.url == "https://api.aimlapi.com/v1/chat/completions")
        #expect(seen.first?.authorization == "Bearer test-key")
    }

    // FoundationNetworking crashes when a URLProtocol fixture reports a redirect, so this runs on Apple platforms.
    #if !canImport(FoundationNetworking)
    @Test
    func `Key is not forwarded when the API redirects to another host`() async throws {
        AIMLAPIFixtureProtocol.reset(redirectTo: "https://evil.example/v1/chat/completions")
        let provider = try Self.provider()
        _ = try? await provider.generateText(request: ProviderRequest(messages: [.user("Hi")]))

        let foreign = AIMLAPIFixtureProtocol.seen.filter { $0.url.hasPrefix("https://evil.example") }
        #expect(foreign.isEmpty)
    }
    #endif

    private static func provider() throws -> AIMLAPIProvider {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [AIMLAPIFixtureProtocol.self]
        return try AIMLAPIProvider(
            modelId: AIMLAPIProvider.defaultModelId,
            configuration: TachikomaConfiguration(apiKeys: ["aimlapi": "test-key"]),
            sessionConfiguration: sessionConfiguration,
        )
    }
}

private final class AIMLAPIFixtureProtocol: URLProtocol {
    struct Seen {
        let url: String
        let authorization: String?
    }

    nonisolated(unsafe) static var seen: [Seen] = []
    nonisolated(unsafe) static var redirectTo: String?

    static func reset(redirectTo: String?) {
        self.seen = []
        self.redirectTo = redirectTo
    }

    override class func canInit(with request: URLRequest) -> Bool {
        ["api.aimlapi.com", "evil.example"].contains(request.url?.host ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = self.request.url else { return }
        Self.seen.append(Seen(
            url: url.absoluteString,
            authorization: self.request.value(forHTTPHeaderField: "Authorization"),
        ))

        if url.host == "api.aimlapi.com", let target = Self.redirectTo, let targetURL = URL(string: target) {
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 307,
                httpVersion: nil,
                headerFields: ["Location": target],
            )!
            var next = self.request
            next.url = targetURL
            self.client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
            self.client?.urlProtocolDidFinishLoading(self)
            return
        }

        let body = #"""
        {"id":"1","object":"chat.completion","created":0,"model":"openai/gpt-5.4-mini",
         "choices":[{"index":0,"message":{"role":"assistant","content":"fixture reply"},"finish_reason":"stop"}],
         "usage":{"prompt_tokens":1,"completion_tokens":2,"total_tokens":3}}
        """#
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"],
        )!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(body.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
