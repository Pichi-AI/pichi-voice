@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Settings screens recreate these owners while the same private profile stays active.
/// Their weak logout registries prune released owners on registration instead of keeping
/// one dead entry per recreation until the next account transition.
@MainActor
final class PrivateSettingsOwnerRegistryTests: XCTestCase {
    private func makeViewModel() -> AIEnhancementSettingsViewModel {
        AIEnhancementSettingsViewModel(settings: .shared, menuBarManager: MenuBarManager(),
                                       promptTest: DictationPromptTestCoordinator())
    }

    func testRecreatedSettingsOwnersKeepRegistriesBounded() {
        // One live owner of each registry stays registered while transient screens churn.
        let liveModel = self.makeViewModel()
        let liveController = PrivateAISettingsController(viewModel: liveModel)
        let modelBaseline = AIEnhancementSettingsViewModel.profileOwnerRegistrationCount
        let controllerBaseline = PrivateAISettingsController.profileOwnerRegistrationCount
        weak var lastModel: AIEnhancementSettingsViewModel?
        weak var lastController: PrivateAISettingsController?
        for _ in 0..<20 {
            autoreleasepool {
                let model = self.makeViewModel()
                let controller = PrivateAISettingsController(viewModel: model)
                lastModel = model
                lastController = controller
            }
        }
        XCTAssertNil(lastModel, "A recreated settings view model is released without an account transition")
        XCTAssertNil(lastController, "A recreated private AI controller is released without an account transition")

        // The next registration prunes every released owner before it appends itself.
        let nextModel = self.makeViewModel()
        let nextController = PrivateAISettingsController(viewModel: nextModel)
        XCTAssertLessThanOrEqual(AIEnhancementSettingsViewModel.profileOwnerRegistrationCount, modelBaseline + 1,
                                 "Recreated view models must not leave dead registrations behind")
        XCTAssertLessThanOrEqual(PrivateAISettingsController.profileOwnerRegistrationCount, controllerBaseline + 1,
                                 "Recreated controllers must not leave dead registrations behind")
        // Pruning never drops a live owner that the logout join must still reach.
        XCTAssertGreaterThanOrEqual(AIEnhancementSettingsViewModel.profileOwnerRegistrationCount, 2)
        XCTAssertGreaterThanOrEqual(PrivateAISettingsController.profileOwnerRegistrationCount, 2)
        withExtendedLifetime((liveModel, liveController, nextModel, nextController)) {}
    }
}
