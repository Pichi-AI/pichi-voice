#if os(macOS)
import Combine
import SwiftUI

/// Removes the video of the meeting that was confirmed, even when the page has moved on.
@MainActor
final class MeetingVideoDeletionModel: ObservableObject {
    nonisolated deinit {}

    enum Failure { case inUse, busy, other }

    struct Request {
        let session: MeetingSession
        let profile: PrivateProfileSnapshot
    }

    /// The page looks at the files again when either of these changes.
    nonisolated struct Check: Equatable, Sendable {
        let sessionID: MeetingSessionID
        let attempts: Int
    }

    @Published var request: Request?
    @Published var failure: Failure?
    @Published private(set) var videoSessionID: MeetingSessionID?
    @Published private(set) var isDeleting = false
    @Published private(set) var attempts = 0
    private let storage: MeetingVideoStorage

    init(storage: MeetingVideoStorage? = nil) { self.storage = storage ?? .shared }

    func check(_ session: MeetingSession) async {
        let hasVideo = await self.storage.hasVideo(of: session)
        if !Task.isCancelled { self.videoSessionID = hasVideo ? session.id : nil }
    }

    func ask(about session: MeetingSession) {
        guard !self.isDeleting else { return }
        self.request = Request(session: session, profile: PrivateProfileStorage.current)
    }

    func delete(_ request: Request) async {
        guard !self.isDeleting else { return }
        self.isDeleting = true
        defer {
            self.isDeleting = false
            self.attempts += 1
        }
        let storage = self.storage
        let owner = PrivateProfileOperationOwner(registerForTransitions: true)
        do {
            try await owner.perform { try await storage.deleteVideo(of: request.session, profile: request.profile) }
            if self.videoSessionID == request.session.id { self.videoSessionID = nil }
        } catch is CancellationError {
            return
        } catch MeetingCoordinatorError.activityInProgress {
            if owner.isCurrent { self.failure = .busy }
        } catch {
            if owner.isCurrent { self.failure = (error as? CocoaError)?.code == .fileWriteNoPermission ? .inUse : .other }
        }
    }
}

struct MeetingVideoDeletion: View {
    let session: MeetingSession
    @ObservedObject var model: MeetingVideoDeletionModel

    var body: some View {
        if self.model.videoSessionID == self.session.id {
            Button { self.model.ask(about: self.session) } label: {
                if self.model.isDeleting {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Delete video", systemImage: "trash")
                }
            }
            .fluidAction(.destructive, quiet: true)
            .disabled(self.model.isDeleting)
            .accessibilityIdentifier("meeting.video.delete")
        }
    }
}

struct MeetingVideoDeletionAlerts: ViewModifier {
    @ObservedObject var model: MeetingVideoDeletionModel

    func body(content: Content) -> some View {
        content
            .alert(
                "Delete video?",
                isPresented: Binding(get: { self.model.request != nil }, set: { if !$0 { self.model.request = nil } }),
                presenting: self.model.request
            ) { request in
                Button("Cancel", role: .cancel) {}
                // Not cancelled with the page: the person has confirmed it.
                Button("Delete video", role: .destructive) { Task { await self.model.delete(request) } }
            } message: { _ in
                Text("The video will be permanently deleted from this Mac. The audio and transcript stay.")
            }
            .alert(
                "Could not delete the video.",
                isPresented: Binding(get: { self.model.failure != nil }, set: { if !$0 { self.model.failure = nil } }),
                presenting: self.model.failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                switch failure {
                case .inUse: Text("The meeting is being played, downloaded or shared. Close the player or wait, then try again.")
                case .busy: Text(MeetingCoordinatorError.activityInProgress.localizedDescription)
                case .other: EmptyView()
                }
            }
    }
}
#endif
