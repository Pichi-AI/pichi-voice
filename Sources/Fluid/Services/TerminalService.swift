import Darwin
import Foundation

/// Simple terminal command execution service
/// All responses are JSON-parsable for easy AI processing
final nonisolated class TerminalService: Sendable {
    // MARK: - JSON Response Types

    struct CommandResult: Codable, Sendable {
        let success: Bool
        let command: String
        let output: String
        let error: String?
        let exitCode: Int32
        let executionTimeMs: Int
    }

    // MARK: - Tool Definition for AI

    /// Returns the tool definition in OpenAI function calling format
    static var toolDefinition: [String: Any] {
        return [
            "type": "function",
            "function": [
                "name": "execute_terminal_command",
                "description": """
                Execute a terminal/shell command on the user's macOS computer.
                Use this for file operations (ls, cat, mkdir, rm), git commands, brew, npm, python, or any CLI tool.

                IMPORTANT: Follow the agentic workflow:
                1. ALWAYS check prerequisites first (file exists, command available)
                2. Execute the main action
                3. Verify the result

                Returns JSON with: success (bool), output (stdout), error (stderr), exitCode, purpose.
                If imagePath is set, the image at that path is shown to you after the command finishes.
                """,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": [
                            "type": "string",
                            "description": "The shell command to execute (e.g., 'ls -la', 'git status', 'rm file.txt')",
                        ],
                        "workingDirectory": [
                            "type": "string",
                            "description": "Optional working directory path. Defaults to user's home directory.",
                        ],
                        "purpose": [
                            "type": "string",
                            "description": """
                            Brief description of why this command is being run. Must be one of:
                            - 'checking' (verifying prerequisites)
                            - 'executing' (main action)
                            - 'verifying' (confirming result)
                            Example: 'Checking if config.json exists'
                            """,
                        ],
                        "imagePath": [
                            "type": "string",
                            "description": """
                            Optional path of an image file to look at once the command succeeds, such as a screenshot \
                            the command just saved. The image is attached to the conversation.
                            """,
                        ],
                    ],
                    "required": ["command", "purpose"],
                ],
            ],
        ]
    }

    // MARK: - Execution

    /// Execute a terminal command and return JSON-parsable result.
    /// `@concurrent` keeps it off the caller's actor; command-mode callers are on the main actor.
    @concurrent
    func execute(
        command: String,
        workingDirectory: String? = nil,
        timeout: TimeInterval = 30
    ) async -> CommandResult {
        let execution = TerminalCommandExecution(command: command, workingDirectory: workingDirectory, timeout: timeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: execution.run())
                }
            }
        } onCancel: {
            execution.cancel()
        }
    }

    /// Convert result to JSON string for AI processing
    func resultToJSON(_ result: CommandResult) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        if let data = try? encoder.encode(result),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }

        // Fallback: always return valid JSON (avoid manual string interpolation of output)
        let fallbackPayload: [String: Any] = [
            "success": result.success,
            "output": result.output,
            "exitCode": Int(result.exitCode),
        ]

        if let data = try? JSONSerialization.data(withJSONObject: fallbackPayload, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }

        // If serialization fails for any reason, return minimal safe JSON
        return #"{"success":false,"output":"<json-serialization-failed>","exitCode":-1}"#
    }
}
