import Combine
import Foundation

/// One sheet, one recording and one immutable account generation. The account
/// adapter runs the supplied check after refreshing permissions, just before IO.
@MainActor final class RecordingShareFlow: ObservableObject {
    typealias Share = RecordingShare
    typealias Check = @MainActor () async throws -> Void
    typealias Send = @MainActor (RecordingShareRequest, Check) async throws -> LegacyAccountHTTPResponse

    struct Services {
        let scope: Share.Scope
        let workspaceName: String
        let current: @MainActor () -> Bool
        let options: @MainActor () async throws -> Share.Content
        let prepare: @MainActor (Share.Content) async throws -> Share.Export
        let verify: @MainActor (Share.Preview) async throws -> Void
        let send: Send
    }

    enum Step { case opening, choose, preview, saved, sharing, confirmGrant, revoked, deleted, closed }
    enum Activity { case loading, preparing, saving, granting, cancelling, checking, revoking, deleting }
    enum Problem { case access, changed, invalid, tooLarge, unavailable, uncertain, cancellation }
    enum Attempt {
        case save(Share.Preview)
        case grant(Share.Grant)
        var cancelRequest: RecordingShareRequest {
            switch self {
            case .save(let preview): .cancel(.recording, preview.id)
            case .grant(let grant): .cancel(.grant, grant.id)
            }
        }
    }

    @Published private(set) var step = Step.opening
    @Published private(set) var activity: Activity?
    @Published private(set) var problem: Problem?
    @Published private(set) var options = Share.Content()
    @Published private(set) var preview: Share.Preview?
    @Published private(set) var saved: Share.Receipt?
    @Published private(set) var members: [Share.Recipient] = []
    @Published private(set) var grant: Share.Grant?
    @Published private(set) var links: [Share.Link] = []
    @Published private(set) var copiedID: String?
    @Published private(set) var readyID: String?
    @Published var selection = Share.Content()
    @Published var recipient: Int?
    @Published var days = 7
    private let services: Services
    private var work: Task<Void, Never>?
    private var retiring: Task<Void, Never>?
    private var attempt: Attempt?
    private var closing = false
    private var cancelling = false

    init(services: Services) { self.services = services }
    var ownerURL: URL? {
        saved.map { services.scope.origin.appendingPathComponent("saved/recordings/" + $0.id) }
    }
    var workspace: String { services.workspaceName }
    var busy: Bool { activity != nil }
    var hasAttempt: Bool { attempt != nil }
    var canCancel: Bool { activity == .saving || activity == .granting || activity == .preparing || (!busy && hasAttempt) }
    var canPrepare: Bool { step == .choose && selection.allowed(by: options) && !busy }
    var canGrant: Bool {
        (step == .sharing || step == .revoked) && !busy && selection.allowed(by: saved?.content ?? .init()) &&
            members.contains { $0.id == recipient } && [1, 7, 30].contains(days)
    }

    func open() {
        guard step == .opening else { return }
        run(.loading) {
            let data = try await self.call(.list(.recording))
            let records = try JSONDecoder().decode([Share.Receipt].self, from: data)
            if let saved = records.first(where: { $0.sessionID == self.services.scope.sessionID }) {
                try self.services.scope.validate(saved, resource: .recording)
                self.saved = saved
                self.step = .saved
            } else {
                let options = try await self.services.options()
                try self.check()
                self.options = options
                self.step = .choose
            }
        }
    }

    func prepare() {
        guard canPrepare else { return }
        let content = selection
        run(.preparing) {
            let export = try await self.services.prepare(content)
            try self.check()
            let preview = try await Share.Preview.make(scope: self.services.scope, selection: content, export: export)
            try self.check()
            self.preview = preview
            self.step = .preview
        }
    }

    func save() {
        guard !busy, !hasAttempt, step == .preview, let preview else { return }
        attempt = .save(preview)
        submit(.save(preview))
    }

    /// No recording bytes are sent when asking for access or granting it.
    func manage() {
        guard !busy, !hasAttempt, let saved else { return }
        run(.loading) {
            let scope = self.services.scope
            let receipts = try JSONDecoder().decode([Share.Receipt].self, from: try await self.call(.list(.grant)))
            let links = try receipts.filter { $0.recordingId == saved.id }.map { try scope.link($0, for: saved, now: Date()) }
            let members = try scope.recipients(try await self.call(.recipients))
            guard Set(links.map(\.id)).count == links.count else { throw Share.Failure.invalid }
            self.links = links
            self.members = members
            self.resetSelection()
            self.step = .sharing
        }
    }

    func reviewGrant(now: Date = Date()) {
        guard canGrant, let saved, let member = members.first(where: { $0.id == recipient }) else { return }
        let expiry = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) + Double(days * 86400))
        grant = Share.Grant(recording: saved.id, recipient: member, expires: expiry, content: selection)
        problem = nil
        step = .confirmGrant
    }

    func share() {
        guard !busy, !hasAttempt, step == .confirmGrant, let grant else { return }
        attempt = .grant(grant)
        submit(.grant(grant))
    }

    func retry() {
        guard !busy, let attempt else { return }
        if cancelling { cancel() } else { submit(attempt) }
    }

    private func submit(_ attempt: Attempt) {
        switch attempt {
        case .save(let preview):
            run(.saving) {
                let response = try await self.call(preview.request) {
                    try await self.services.verify(preview)
                }
                self.saved = try preview.verified(response, scope: self.services.scope)
                self.attempt = nil
                self.clearPreview()
                self.step = .saved
            }
        case .grant(let grant):
            run(.granting) {
                guard let saved = self.saved, saved.id == grant.recording, grant.expires > Date() else { throw Share.Failure.invalid }
                let response = try await self.call(grant.request)
                let receipt = try JSONDecoder().decode(Share.Receipt.self, from: response)
                let link = try self.services.scope.link(receipt, for: saved, now: Date())
                guard link.recipient == grant.recipient.id, link.content == grant.content,
                      abs(link.expiry.timeIntervalSince(grant.expires)) < 1 else { throw Share.Failure.invalid }
                self.links.removeAll { $0.id == link.id }
                self.links.insert(link, at: 0)
                self.attempt = nil
                self.resetSelection()
                self.readyID = link.id
                self.step = .sharing
            }
        }
    }

    func copy(_ link: Share.Link, using copy: @escaping @MainActor (URL) -> Void) {
        guard !busy, !hasAttempt, let saved, links.contains(link) else { return }
        run(.checking) {
            let data = try await self.call(.read(.grant, link.id))
            let receipt = try JSONDecoder().decode(Share.Receipt.self, from: data)
            guard try self.services.scope.link(receipt, for: saved, now: Date()) == link else { throw Share.Failure.invalid }
            copy(link.url)
            self.copiedID = link.id
        }
    }

    func revoke(_ link: Share.Link) {
        guard !busy, !hasAttempt, links.contains(link) else { return }
        run(.revoking) {
            _ = try await self.call(.delete(.grant, link.id), success: [204])
            self.links.removeAll { $0.id == link.id }
            self.readyID = nil
            self.step = .revoked
        }
    }

    func deleteSaved() {
        guard !busy, !hasAttempt, step == .saved, let saved else { return }
        run(.deleting) {
            _ = try await self.call(.delete(.recording, saved.id), success: [204])
            self.saved = nil
            self.links = []
            self.step = .deleted
        }
    }

    func back() {
        guard !busy, !hasAttempt else { return }
        problem = nil
        switch step {
        case .preview: clearPreview(); step = .choose
        case .confirmGrant: grant = nil; step = .sharing
        case .sharing, .revoked: resetSelection(); step = .saved
        default: break
        }
    }

    /// Join the local producer first. A late server commit is handled by the
    /// operation's own cancel endpoint, never by deleting a different resource.
    func cancel() {
        guard canCancel else { return }
        cancelling = true
        let previous = work
        previous?.cancel()
        retiring = previous
        work = nil
        run(.cancelling) {
            await previous?.value
            self.retiring = nil
            try self.check()
            if let attempt = self.attempt {
                _ = try await self.call(attempt.cancelRequest, success: [204])
            }
            self.attempt = nil
            self.cancelling = false
            self.clearPreview()
            self.resetSelection()
            self.step = self.saved == nil ? .choose : .sharing
        }
    }

    func close() async {
        closing = true
        work?.cancel()
        await work?.value
        await retiring?.value
        retiring = nil
        activity = nil
        work = nil
        attempt = nil
        clearPreview()
        resetSelection()
        members = []
        links = []
        saved = nil
        step = .closed
    }

    func join() async { await work?.value }

    private func resetSelection() {
        grant = nil
        selection = .init()
        recipient = nil
        days = 7
        readyID = nil
        copiedID = nil
    }

    private func clearPreview() {
        preview?.export.files?.remove()
        preview = nil
    }

    private func check() throws {
        try Task.checkCancellation()
        guard !closing, services.current() else { throw Share.Failure.access }
    }

    private func call(_ request: RecordingShareRequest, success: Set<Int> = [200, 201],
                      verify: Check = {}) async throws -> Data {
        try check()
        let response = try await services.send(request) {
            try await verify()
            try self.check()
        }
        try check()
        guard success.contains(response.status) else {
            switch response.status {
            case 401, 403, 404: throw Share.Failure.access
            case 413: throw Share.Failure.tooLarge
            case 400, 409, 422: throw Share.Failure.invalid
            default: throw Share.Failure.unavailable
            }
        }
        return response.body
    }

    private func run(_ action: Activity, operation: @escaping @MainActor () async throws -> Void) {
        guard work == nil, !closing else { return }
        activity = action
        problem = nil
        copiedID = nil
        work = Task {
            do {
                try self.check()
                try await operation()
            } catch {
                if Task.isCancelled { return }
                if self.cancelling { self.problem = .cancellation } else {
                    switch error {
                    case Share.Failure.access, AccountError.permissionDenied, AccountError.reauthenticationRequired,
                         AccountError.staleOperation: self.problem = .access
                    case Share.Failure.changed: self.problem = .changed
                    case Share.Failure.tooLarge: self.problem = .tooLarge
                    case Share.Failure.invalid: self.problem = .invalid
                    default: self.problem = self.hasAttempt ? .uncertain : .unavailable
                    }
                }
            }
            guard !Task.isCancelled else { return }
            self.activity = nil
            self.work = nil
        }
    }
}
