import Foundation

/// Pichi: a command's image comes only from Command Mode's capture folder, and each capture is removed once the
/// command that made it is done with it. See `CommandImageCaptures`.
extension CommandModeService {
    /// Reads the capture for the model and removes it; a path outside the capture folder is refused before reading.
    func loadCommandImage(path: String) async throws -> CommandImageAttachment {
        let data = try await CommandImageCaptures.take(path: path, folder: CommandScreenshots.root)
        do {
            return try await CommandImageAttachment.load(data: data)
        } catch {
            throw CommandImageCaptures.Refusal.unreadable(path: path)
        }
    }

    /// Runs after every command with an image path, so a capture that was refused, failed or not needed goes too.
    func discardCommandImage(at path: String) {
        CommandImageCaptures.remove(path: path, folder: CommandScreenshots.root)
    }
}
