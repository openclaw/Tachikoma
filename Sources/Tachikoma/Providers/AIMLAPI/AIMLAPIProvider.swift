import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Provider for AI/ML API (https://aimlapi.com), an OpenAI-compatible gateway to many hosted models.
///
/// The API key is read from `AIMLAPI_API_KEY` (or `AIML_API_KEY`). Requests only go to
/// `https://api.aimlapi.com`; use `.openaiCompatible` for proxies or other hosts. Unless a custom
/// `session` is injected, redirects that leave that host are refused so the key is not forwarded.
@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
public final class AIMLAPIProvider: ModelProvider {
    /// Model used when AI/ML API is selected without an explicit model.
    public static let defaultModelId = "openai/gpt-5.4-mini"
    static let trustedHost = "api.aimlapi.com"

    public let modelId: String
    public let baseURL: String?
    public let apiKey: String?
    public let capabilities: ModelCapabilities
    private let session: URLSession

    public init(
        modelId: String,
        configuration: TachikomaConfiguration,
        session: URLSession? = nil,
        sessionConfiguration: URLSessionConfiguration = .default,
    ) throws {
        self.modelId = modelId

        let baseURL = configuration.getBaseURL(for: .aimlapi) ?? "https://api.aimlapi.com/v1"
        guard Self.isTrustedURL(URL(string: baseURL)) else {
            throw TachikomaError.invalidConfiguration(
                "AI/ML API base URL must use https://\(Self.trustedHost); use an OpenAI-compatible provider for other hosts",
            )
        }
        self.baseURL = baseURL
        self.session = session ?? URLSession(
            configuration: sessionConfiguration,
            delegate: AIMLAPIRedirectGuard(),
            delegateQueue: nil,
        )

        if let key = configuration.getAPIKey(for: .aimlapi) {
            self.apiKey = key
        } else {
            throw TachikomaError.authenticationFailed("AIMLAPI_API_KEY not found")
        }

        let hasLargeClaudeLimits = LanguageModel.Anthropic.hasMillionTokenContext(modelId: modelId)
        let gpt56Model = LanguageModel.OpenAI.gpt56Model(for: modelId)
        self.capabilities = ModelCapabilities(
            supportsVision: true,
            supportsTools: true,
            supportsStreaming: !LanguageModel.Anthropic.hasStreamingRefusalRisk(modelId: modelId),
            contextLength: hasLargeClaudeLimits ? 1_000_000 : (gpt56Model?.contextLength ?? 128_000),
            maxOutputTokens: hasLargeClaudeLimits || gpt56Model != nil ? 128_000 : 4096,
        )
    }

    /// Whether a URL points at the AI/ML API host over HTTPS. Credentials are only sent to such URLs.
    static func isTrustedURL(_ url: URL?) -> Bool {
        guard
            let url,
            url.scheme?.lowercased() == "https",
            let host = url.host?.lowercased() else
        {
            return false
        }
        return host == self.trustedHost
    }

    public func generateText(request: ProviderRequest) async throws -> ProviderResponse {
        guard let baseURL, let apiKey else {
            throw TachikomaError.invalidConfiguration("AI/ML API provider missing base URL or API key")
        }

        return try await OpenAICompatibleHelper.generateText(
            request: request,
            modelId: self.modelId,
            baseURL: baseURL,
            apiKey: apiKey,
            providerName: "AI/ML API",
            session: self.session,
        )
    }

    public func streamText(request: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        guard let baseURL, let apiKey else {
            throw TachikomaError.invalidConfiguration("AI/ML API provider missing base URL or API key")
        }
        guard !LanguageModel.Anthropic.hasStreamingRefusalRisk(modelId: self.modelId) else {
            throw TachikomaError.invalidConfiguration("\(self.modelId) does not support streaming")
        }

        return try await OpenAICompatibleHelper.streamText(
            request: request,
            modelId: self.modelId,
            baseURL: baseURL,
            apiKey: apiKey,
            providerName: "AI/ML API",
            session: self.session,
        )
    }
}

/// Refuses redirects that leave the AI/ML API host so the bearer token is never forwarded elsewhere.
final class AIMLAPIRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        completionHandler(Self.allowedRedirect(request))
    }

    static func allowedRedirect(_ request: URLRequest) -> URLRequest? {
        AIMLAPIProvider.isTrustedURL(request.url) ? request : nil
    }
}
