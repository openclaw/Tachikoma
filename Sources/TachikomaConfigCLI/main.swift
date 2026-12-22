import Foundation
import Tachikoma

@main
struct TKConfigCLI {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())

        if args.first == "config" {
            args.removeFirst()
        }
        if args.isEmpty || args.contains("--help") || args.contains("-h") {
            self.printUsage()
            return
        }
        if args == ["--version"] {
            print("tachikoma \(tachikomaVersion)")
            return
        }

        let command = args.removeFirst()
        let options = self.parseOptions(args, command: command)
        let values = options.values
        switch command {
        case "add":
            guard values.count == 2 else { self.fail("Expected a provider and a nonblank secret.") }
            await self.handleAdd(provider: values[0], secret: values[1], timeout: options.timeout)
        case "login":
            guard values.count == 1 else { self.fail("Expected a provider.") }
            await self.handleLogin(provider: values[0], timeout: options.timeout, noBrowser: options.noBrowser)
        case "status", "show":
            guard values.isEmpty else { self.fail("Unexpected argument. Status checks all providers.") }
            await self.handleStatus(timeout: options.timeout)
        case "init":
            guard values.isEmpty else { self.fail("Unexpected argument for init.") }
            self.handleInit()
        default:
            self.fail("Unknown command.")
        }
    }

    private static func fail(_ message: String) -> Never {
        print("Error: \(message) Run 'tachikoma config --help' for usage.")
        exit(1)
    }

    private struct Options {
        var values: [String] = []
        var timeout: Double = 30
        var noBrowser = false
    }

    private static func parseOptions(_ arguments: [String], command: String) -> Options {
        var options = Options()
        var args = arguments.makeIterator()
        var hasTimeout = false
        while let arg = args.next() {
            switch arg {
            case "--timeout" where command != "init":
                guard
                    !hasTimeout, let value = args.next(), let seconds = Double(value),
                    seconds.isFinite, seconds > 0, seconds < Double(Int.max) else
                {
                    self.fail("--timeout requires one finite, positive number of seconds.")
                }
                options.timeout = seconds
                hasTimeout = true
            case "--no-browser" where command == "login":
                options.noBrowser = true
            default:
                guard !arg.hasPrefix("--"), !arg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.fail("Unexpected option or blank argument.")
                }
                options.values.append(arg)
            }
        }
        return options
    }

    private static func printUsage() {
        print("""
        tachikoma config commands:
          config add <provider> <secret> [--timeout <sec>]
          config login <provider> [--timeout <sec>] [--no-browser]
          config status [--timeout <sec>]   # alias: show
          config init                       # prints guidance, does not write by default

        Providers: openai | anthropic | grok | xai | gemini | openrouter
        Options: --help, -h, --version
        """)
    }

    private static func handleAdd(provider: String, secret: String, timeout: Double) async {
        guard let pid = TKProviderId.normalize(provider) else {
            print("Unsupported provider. Use openai|anthropic|grok|xai|gemini")
            exit(1)
        }
        let result = await TKAuthManager.shared.validate(provider: pid, secret: secret, timeout: timeout)
        do {
            if let key = pid.credentialKeys.first {
                try TKAuthManager.shared.setCredential(key: key, value: secret)
            }
        } catch {
            print("Failed to store credential: \(error)")
            exit(1)
        }
        switch result {
        case .success: print("[ok] Stored and validated \(pid.displayName)")
        case let .failure(reason): print("[warn] Stored but validation failed: \(reason)")
        case let .timeout(sec): print("[warn] Stored but validation timed out after \(Int(sec))s")
        }
    }

    private static func handleLogin(provider: String, timeout: Double, noBrowser: Bool) async {
        guard let pid = TKProviderId.normalize(provider), pid.supportsOAuth else {
            print("OAuth supported providers: openai, anthropic")
            exit(1)
        }
        let result = await TKAuthManager.shared.oauthLogin(provider: pid, timeout: timeout, noBrowser: noBrowser)
        switch result {
        case .success: print("[ok] OAuth tokens stored for \(pid.displayName)")
        case let .failure(reason):
            print("[error] \(reason)")
            exit(1)
        }
    }

    private static func handleInit() {
        let lines = TKConfigMessages.initGuidance.map { $0.replacingOccurrences(
            of: "{path}",
            with: "~/.tachikoma/config.json",
        ) }
        print(lines.joined(separator: "\n"))
    }

    private static func handleStatus(timeout: Double) async {
        print("Providers:")
        for pid in [TKProviderId.openai, .anthropic, .grok, .gemini, .openrouter] {
            let status = await TKConfigCLI.status(for: pid, timeout: timeout)
            print("  \(pid.displayName): \(status)")
        }
    }

    private static func status(for pid: TKProviderId, timeout: Double) async -> String {
        let env = ProcessInfo.processInfo.environment
        if let source = envSource(pid: pid, env: env) {
            let validation = await TKAuthManager.shared.validate(provider: pid, secret: source.value, timeout: timeout)
            return self.describe(source: "env \(source.key)", validation: validation)
        }
        let credsSource = self.credentialSource(pid: pid)
        switch credsSource {
        case let .some(source):
            let validation = await TKAuthManager.shared.validate(provider: pid, secret: source.value, timeout: timeout)
            return self.describe(source: "credentials \(source.key)", validation: validation)
        case .none:
            return "missing"
        }
    }

    private static func envSource(pid: TKProviderId, env: [String: String]) -> (key: String, value: String)? {
        switch pid {
        case .openai:
            if let v = env["OPENAI_API_KEY"], !v.isEmpty {
                return ("OPENAI_API_KEY", v)
            }
        case .anthropic:
            if let v = env["ANTHROPIC_API_KEY"], !v.isEmpty {
                return ("ANTHROPIC_API_KEY", v)
            }
        case .grok:
            for k in ["GROK_API_KEY", "X_AI_API_KEY", "XAI_API_KEY"] {
                if let v = env[k], !v.isEmpty {
                    return (k, v)
                }
            }
        case .gemini:
            if let v = env["GEMINI_API_KEY"], !v.isEmpty {
                return ("GEMINI_API_KEY", v)
            }
        case .openrouter:
            if let v = env["OPENROUTER_API_KEY"], !v.isEmpty {
                return ("OPENROUTER_API_KEY", v)
            }
        }
        return nil
    }

    private static func credentialSource(pid: TKProviderId) -> (key: String, value: String)? {
        let manager = TKAuthManager.shared
        switch pid {
        case .openai:
            if let v = manager.credentialValue(for: "OPENAI_ACCESS_TOKEN") {
                return ("OPENAI_ACCESS_TOKEN", v)
            }
            if let v = manager.credentialValue(for: "OPENAI_API_KEY") {
                return ("OPENAI_API_KEY", v)
            }
        case .anthropic:
            if let v = manager.credentialValue(for: "ANTHROPIC_ACCESS_TOKEN") {
                return ("ANTHROPIC_ACCESS_TOKEN", v)
            }
            if let v = manager.credentialValue(for: "ANTHROPIC_API_KEY") {
                return ("ANTHROPIC_API_KEY", v)
            }
        case .grok:
            for k in ["GROK_API_KEY", "X_AI_API_KEY", "XAI_API_KEY"] {
                if let v = manager.credentialValue(for: k) {
                    return (k, v)
                }
            }
        case .gemini:
            if let v = manager.credentialValue(for: "GEMINI_API_KEY") {
                return ("GEMINI_API_KEY", v)
            }
        case .openrouter:
            if let v = manager.credentialValue(for: "OPENROUTER_API_KEY") {
                return ("OPENROUTER_API_KEY", v)
            }
        }
        return nil
    }

    private static func describe(source: String, validation: TKValidationResult) -> String {
        switch validation {
        case .success:
            "ready (\(source), validated)"
        case let .failure(reason):
            "stored (\(source), validation failed: \(reason))"
        case let .timeout(sec):
            "stored (\(source), validation timed out after \(Int(sec))s)"
        }
    }
}
