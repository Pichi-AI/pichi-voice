@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Command Mode keeps a chat's screenshot in a temporary folder outside the profile's storage.
/// A profile transition retires that profile's chats, so their screenshots must not outlast it.
@MainActor
final class CommandScreenshotProfileTransitionTests: XCTestCase {
    func testProfileTransitionRemovesTheRetiredChatsScreenshots() throws {
        let suite = "CommandScreenshotProfileTransition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let manager = FileManager.default
        let rootExisted = manager.fileExists(atPath: CommandScreenshots.root.path)
        let store = ChatHistoryStore(defaults: defaults)
        let folders = [store.createNewChat().id, store.createNewChat().id].map { id in
            URL(fileURLWithPath: CommandScreenshots.screenPath(forChat: id)).deletingLastPathComponent()
        }
        defer {
            for folder in folders {
                try? manager.removeItem(at: folder)
            }
            if !rootExisted, (try? manager.contentsOfDirectory(atPath: CommandScreenshots.root.path))?.isEmpty == true {
                try? manager.removeItem(at: CommandScreenshots.root)
            }
            defaults.removePersistentDomain(forName: suite)
        }
        for folder in folders {
            let screenshot = folder.appendingPathComponent("screen.png").path
            XCTAssertTrue(manager.createFile(atPath: screenshot, contents: Data("synthetic screenshot".utf8)))
        }

        store.prepareForProfileTransition()

        for folder in folders {
            XCTAssertFalse(manager.fileExists(atPath: folder.path), "a retired profile's screenshots go with its chats")
        }
    }
}
