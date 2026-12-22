import Foundation
import Tachikoma

// Using shared OpenAIAPIMode enum from Tachikoma

@main
struct GPT5CLI {
    static func main() async {
        var args = CommandLine.arguments.dropFirst()
        if args.contains("--help") || args.contains("-h") {
            self.usage()
            return
        }
        if args.elementsEqual(["--version"]) {
            print("gpt5cli \(tachikomaVersion)")
            return
        }

        var apiMode = OpenAIAPIMode.responses
        var modelName = "gpt-5"
        var openAIModel = LanguageModel.OpenAI.gpt5
        var queryArgs: [String] = []
        while let arg = args.popFirst() {
            switch arg {
            case "--api":
                guard let value = args.popFirst(), let mode = OpenAIAPIMode(rawValue: value) else {
                    print("Error: --api requires 'chat' or 'responses'.")
                    exit(1)
                }
                apiMode = mode
            case "--model":
                guard let value = args.popFirst(), let model = self.model(named: value) else {
                    print("Error: --model requires gpt-5, gpt-5-mini or gpt-5-nano.")
                    exit(1)
                }
                openAIModel = model
                modelName = value
            default:
                guard !arg.hasPrefix("--") else {
                    print("Unknown option: \(arg)")
                    self.usage()
                    exit(1)
                }
                queryArgs.append(arg)
            }
        }

        let query = queryArgs.joined(separator: " ")
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            self.usage()
            exit(1)
        }

        // Check for API key
        guard ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.isEmpty == false else {
            print("Error: OPENAI_API_KEY environment variable not set")
            print("Set it with: export OPENAI_API_KEY='your-api-key'")
            exit(1)
        }

        // Display configuration
        print("🔐 API Key: Configured")
        print("🤖 Model: \(modelName)")
        print("🌐 API: \(apiMode.displayName)")
        print("---")

        do {
            print("🚀 Sending query...")
            print("📝 Query: \(query)")
            print("---")

            // Generate response based on API mode
            let config = TachikomaConfiguration.current
            let messages: [ModelMessage] = [.user(query)]
            let request = ProviderRequest(
                messages: messages,
                tools: nil,
                settings: GenerationSettings(maxTokens: 2000),
            )

            let providerResponse: ProviderResponse

            if apiMode == .chat {
                // Force Chat Completions API by creating OpenAIProvider directly
                let provider = try OpenAIProvider(model: openAIModel, configuration: config)
                providerResponse = try await provider.generateText(request: request)
                print("✅ Using Chat Completions API")
            } else {
                // Force Responses API by creating OpenAIResponsesProvider directly
                let provider = try OpenAIResponsesProvider(model: openAIModel, configuration: config)
                providerResponse = try await provider.generateText(request: request)
                print("✅ Using Responses API")
            }

            // Create a simple response object for display
            let response = GenerateTextResult(
                text: providerResponse.text,
                usage: providerResponse.usage,
                finishReason: providerResponse.finishReason,
                steps: [],
                messages: messages,
            )

            // Print the response
            print("\n💬 Response:")
            print(response.text)

            // Print usage information if available
            if let usage = response.usage {
                print("\n📊 Usage:")
                print("  Input tokens: \(usage.inputTokens)")
                print("  Output tokens: \(usage.outputTokens)")
                print("  Total tokens: \(usage.totalTokens)")
            }
        } catch {
            print("\n❌ Error: \(error)")
            exit(1)
        }
    }

    private static func model(named value: String) -> LanguageModel.OpenAI? {
        switch value.lowercased() {
        case "gpt-5", "gpt5": .gpt5
        case "gpt-5-mini", "gpt5-mini": .gpt5Mini
        case "gpt-5-nano", "gpt5-nano": .gpt5Nano
        default: nil
        }
    }

    private static func usage() {
        print("Usage: gpt5cli [--api chat|responses] [--model gpt-5|gpt-5-mini|gpt-5-nano] <query>")
        print("       gpt5cli --help | --version")
        print("Example: gpt5cli --api chat \"What is the capital of France?\"")
        print("Example: gpt5cli --api responses --model gpt-5-mini \"Explain quantum computing\"")
    }
}
