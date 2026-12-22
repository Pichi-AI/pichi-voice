import Foundation

/// Pichi: images of the user's screen leave the device only after the profile allowed it, as with the screen
/// consents of Dictation and Edit Mode. A command's image comes only from Command Mode's capture folder, and
/// each capture is removed once the command that made it is done with it. See `CommandImageCaptures`.
extension CommandModeService {
    /// Why the next command would be dropped without a word. The composer keeps its text itself.
    var refusalOfNextCommand: String? {
        if self.pendingCommand != nil { return "Command Awaiting Approval" }
        return self.isProcessing ? "The previous command is still running" : nil
    }

    /// The profile's answer: nil until it is asked, then whether screenshots and images may go to the model.
    var commandImageSharing: Bool? { SettingsStore.shared.commandModeImageSharing }

    /// A command that would send a capture waits for the profile's answer, also when commands run without asking.
    func awaitsImageConsent(for imagePath: String?) -> Bool {
        guard let imagePath, !imagePath.isEmpty, self.commandImageSharing == nil else { return false }
        return CommandImageCaptures.isInFolder(imagePath, folder: CommandScreenshots.root)
    }

    /// Answers the consent card. The answer is kept for the profile and the command runs either way: without
    /// consent its capture is removed unsent and the model gets only the command's text result.
    func runPendingCommand(_ id: String, sendingImages allowed: Bool) async {
        guard self.pendingCommand?.id == id, !self.isProcessing else { return }
        SettingsStore.shared.commandModeImageSharing = allowed
        await self.confirmAndExecute()
    }

    /// Reads the capture for the model and removes it. A path outside the capture folder is refused before
    /// reading, and so is every capture while the profile has not allowed sending images.
    func loadCommandImage(path: String) async throws -> CommandImageAttachment {
        let folder = CommandScreenshots.root
        guard CommandImageCaptures.isInFolder(path, folder: folder) else {
            throw CommandImageCaptures.Refusal.outsideFolder(path: path, folder: folder.standardizedFileURL.path)
        }
        guard self.commandImageSharing == true else { throw CommandImageCaptures.Refusal.sharingOff }
        let data = try await CommandImageCaptures.take(path: path, folder: folder)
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

    /// The screen part of the system prompt once the profile declined: the model is not asked to look.
    static let screenWithoutImageSharingPrompt = """
    ## THE USER'S SCREEN
    The user hasn't allowed Command Mode to send screenshots or images, so you can't see their screen or image files.
    Never pass imagePath. If the request refers to something on screen ("this", "that", "here", "this error/page/email")
    with nothing earlier in the conversation it could mean, ask the user to paste or describe it, and mention that they
    can allow sending screenshots and images in Command Mode's approval menu.
    """
}
