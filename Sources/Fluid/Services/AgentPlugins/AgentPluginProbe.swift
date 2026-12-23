import Foundation

/// Asks the helper inside the app the way an agent does, so the page can say that the plugin really answers.
nonisolated enum AgentPluginProbe {
    enum Outcome: Equatable, Sendable {
        case answers
        case silent(String)
    }

    /// Runs the helper once: greeting, list of tools, end of input. No record is read.
    static func run(helper: URL, variables: [String: String], timeout: TimeInterval = 10) async -> Outcome {
        let requests: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                "protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "self-check", "version": "1"],
            ] as [String: Any]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
        ]
        var input = Data()
        for request in requests {
            guard let line = try? JSONSerialization.data(withJSONObject: request) else { continue }
            input += line + Data("\n".utf8)
        }
        do {
            let result = try await AgentCommand.run(helper, ["mcp"], environment: variables, input: input, timeout: timeout)
            return self.outcome(of: result)
        } catch AgentCommand.Failure.timedOut {
            return .silent(AppBrand.text("FluidVoice did not answer the agents in time."))
        } catch let AgentCommand.Failure.couldNotStart(message) {
            return .silent(message)
        } catch {
            return .silent(error.localizedDescription)
        }
    }

    static func outcome(of result: AgentCommand.Result) -> Outcome {
        for line in result.output.split(separator: UInt8(ascii: "\n")) {
            guard let answer = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], answer["id"] as? Int == 2,
                  let tools = (answer["result"] as? [String: Any])?["tools"] as? [Any], !tools.isEmpty else { continue }
            return .answers
        }
        return .silent(result.message.isEmpty || result.status == 0
            ? AppBrand.text("FluidVoice gave the agents no answer. Restart the app and try again.") : result.message)
    }
}
