import Foundation

// MARK: - Local diagnostics trigger

extension GlobalHotkeyManager {
    /// Lets a local script run the exact hotkey toggle path for latency
    /// reproduction. Inert unless the defaults flag is set on this machine.
    func registerDebugToggleTriggerIfEnabled() {
        guard Self.debugTriggerAllowed(diagnosticsEnabled: DebugLogger.diagnosticsEnabled,
                                       flag: UserDefaults.standard.bool(forKey: "FluidDebugRemoteToggleEnabled")) else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("\(AppBrand.bundleIdentifier).debug.toggleRecording"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                DebugLogger.shared.info("Debug toggle trigger received", source: "GlobalHotkeyManager")
                self?.toggleRecording()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("\(AppBrand.bundleIdentifier).debug.pasteLastTranscript"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                DebugLogger.shared.info("Debug paste-last trigger received", source: "GlobalHotkeyManager")
                self?.triggerPasteLastTranscription(isAutorepeat: false)
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("\(AppBrand.bundleIdentifier).debug.showPasteFailure"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                DeliveryFailureOverlayController.shared.show(
                    kind: .noEditableTarget,
                    transcript: "The quick brown fox jumps over the lazy dog and keeps going for a while"
                )
            }
        }
        DebugLogger.shared.info("Debug toggle trigger enabled", source: "GlobalHotkeyManager")
    }

    /// Any process of the same user can write the defaults flag and post these notifications, which
    /// would record under this app's microphone grant and paste. Shipped builds never honour it;
    /// debug and diagnostics-enabled local builds keep the trigger.
    nonisolated static func debugTriggerAllowed(diagnosticsEnabled: Bool, flag: Bool) -> Bool {
        diagnosticsEnabled && flag
    }
}
