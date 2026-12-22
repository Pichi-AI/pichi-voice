import Combine
import Foundation

/// Why new recordings keep no audio whatever the saved choice says. The coordinator records to
/// memory only whenever protected storage is required; the saved choice itself is never rewritten.
nonisolated enum MobileAudioStorageOverride: Equatable, Sendable {
    case encryption, drafts

    init?(encryptsLocalRecordings: Bool, deliversDrafts: Bool) {
        if deliversDrafts { self = .drafts }
        else if encryptsLocalRecordings { self = .encryption }
        else { return nil }
    }

    var explanation: String {
        switch self {
        case .encryption:
            return AppLocalization.text("Audio is not saved while data on this device is encrypted. Only the transcript is kept. Your choice applies again when encryption is off.")
        case .drafts:
            return AppLocalization.text("Audio is not saved while new transcripts are saved to your account as drafts. Only the transcript is kept. Your choice applies again when drafts are off.")
        }
    }
}

#if os(iOS)
import SwiftUI

/// Follows the two choices that force recording without audio: local encryption and draft delivery.
private struct MobileAudioStorageOverrideTracking: ViewModifier {
    @Binding var value: MobileAudioStorageOverride?
    let publication: PichiCloudPublicationService?
    let settings: SettingsStore

    func body(content: Content) -> some View {
        content
            .onAppear { update(publication?.snapshot) }
            // Another store bound to the same profile can change the encryption choice.
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: RunLoop.main)) { _ in update(publication?.snapshot) }
            .onReceive(publication?.$snapshot.eraseToAnyPublisher()
                ?? Empty<PichiCloudPublicationSnapshot, Never>().eraseToAnyPublisher()) { update($0) }
    }

    private func update(_ snapshot: PichiCloudPublicationSnapshot?) {
        value = MobileAudioStorageOverride(encryptsLocalRecordings: settings.meetingEncryptLocalRecordings,
            deliversDrafts: publication?.isLegacySession == true && snapshot?.cloudSyncEnabled == true)
    }
}

extension View {
    func trackingAudioStorageOverride(_ value: Binding<MobileAudioStorageOverride?>,
                                      publication: PichiCloudPublicationService?,
                                      settings: SettingsStore) -> some View {
        modifier(MobileAudioStorageOverrideTracking(value: value, publication: publication, settings: settings))
    }
}
#endif
