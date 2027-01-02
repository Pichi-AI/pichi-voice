import Combine
import Foundation

/// Transient UI commands only. The shared service owns authentication, credentials,
/// profile transitions and cancellation. One action lock also covers workspace selection,
/// whose service contract deliberately has no separate published busy state.
@MainActor
final class MobileAccountInteraction: ObservableObject {
    enum Action { case signIn, switchPerson, workspace, organization, logout, cancel, guest }
    @Published private(set) var action: Action?
    @Published private(set) var presentationRevision = UUID()
    @Published private var selectionError: (generation: UUID, code: AccountError)?
    let session: AccountSessionService
    private let requireTransitionAdmission: @MainActor () throws -> Void
    private var operation: Task<Void, Never>?
    private var operationID: UUID?

    init(session: AccountSessionService, requireTransitionAdmission: @escaping @MainActor () throws -> Void) {
        self.session = session; self.requireTransitionAdmission = requireTransitionAdmission
    }

    var error: AccountError? {
        selectionError?.generation == session.generation ? selectionError?.code : nil
    }

    var canSignIn: Bool {
        action == nil && session.isSignInAvailable
            && (session.state == .signedOut || session.state == .reauthenticationRequired)
    }

    func signIn() {
        guard canSignIn else { return }
        begin(.signIn) { await self.session.signIn() }
    }

    func signIn(email: String, password: String) {
        guard canSignIn else { return }
        begin(.signIn) { await self.session.signIn(email: email, password: password) }
    }

    func switchPerson() {
        guard action == nil, session.state == .signedIn, session.isSignInAvailable,
              let expected = session.context, session.isCurrent(expected) else { return }
        begin(.switchPerson) {
            guard self.session.isCurrent(expected) else { return }
            do { try self.requireTransitionAdmission() }
            catch { self.selectionError = (expected.generation, error as? AccountError ?? .busy); return }
            await self.session.switchPerson()
        }
    }

    func selectWorkspace(organizationID: String, workspaceID: String) {
        guard action == nil, session.state == .signedIn, session.isSignInAvailable,
              let expected = session.context, session.isCurrent(expected) else { return }
        begin(.workspace) {
            guard self.session.isCurrent(expected) else { return }
            do {
                try self.requireTransitionAdmission()
                try await self.session.selectWorkspace(organizationID: organizationID, workspaceID: workspaceID)
            }
            catch {
                // Validation may fail before the service publishes an error. A replaced
                // account/generation must never acquire this former selection's error.
                if self.session.context == expected, self.session.generation == expected.generation {
                    self.selectionError = (expected.generation, error as? AccountError ?? .networkUnavailable)
                }
            }
        }
    }

    func selectLegacyOrganization(_ organizationID: String) {
        guard action == nil, session.isLegacySession, let expected = session.context,
              session.isCurrent(expected) else { return }
        begin(.organization) {
            guard self.session.isCurrent(expected) else { return }
            do {
                try self.requireTransitionAdmission()
                try await self.session.selectLegacyOrganization(organizationID)
            } catch {
                if self.session.generation == expected.generation {
                    self.selectionError = (expected.generation, error as? AccountError ?? .networkUnavailable)
                }
            }
        }
    }

    func logout() {
        guard action == nil else { return }
        begin(.logout) { await self.session.logout() }
    }

    func cancelSignIn() {
        guard action == .signIn || action == .switchPerson || session.state == .signingIn else { return }
        let previous = operation
        begin(.cancel) {
            await self.session.cancelSignIn()
            await previous?.value
        }
    }

    func continueAsGuest(_ completion: @escaping @MainActor () -> Void) {
        guard action == nil || action == .signIn || action == .switchPerson else { return }
        let previous = operation
        begin(.guest) {
            // Restoration retains signedOut while doing work. Explicit guest choice
            // must join all shared account work, rather than infer it from view state.
            if self.session.isLegacySession { await self.session.retireLegacySession() }
            else { await self.session.logout() }
            await previous?.value
            guard self.session.context == nil,
                  self.session.presentationError == nil || self.session.presentationError == .revocationUnavailable,
                  self.session.state == .signedOut || self.session.state == .unconfigured else { return }
            completion()
        }
    }

    func cancelOwnedSignInOnDisappear(profileBoundaryChanged: Bool = false) {
        // Native tab/split navigation can retain a hidden Account panel. Retire its
        // transient draft and focus even when no authentication task is running.
        presentationRevision = UUID()
        guard !profileBoundaryChanged, action == .signIn || action == .switchPerson else { return }
        cancelSignIn()
    }

    func privateProjectionDidChange() { selectionError = nil }

    /// Focused synthetic tests can join the actual command without polling view state.
    func waitUntilIdle() async {
        while let pending = operation { await pending.value }
    }

    private func begin(_ action: Action, perform: @escaping @MainActor () async -> Void) {
        let id = UUID()
        operationID = id; self.action = action; selectionError = nil
        operation = Task { @MainActor in
            await perform()
            guard self.operationID == id else { return }
            self.operation = nil; self.operationID = nil; self.action = nil
        }
    }
}

/// Serializes transient view commands only. The injected facade owns durable settings,
/// delivery, polling and network cancellation. Existing private publication jobs retain
/// each command until it joins, including a coherent OFF operation during navigation.
@MainActor
final class MobileCloudInteraction: ObservableObject {
    enum Action: Equatable {
        case toggle(Bool), retention(Bool), pause, resume, send(UUID), retry(UUID)
    }
    @Published private(set) var action: Action?
    @Published private(set) var failed = false
    let publications: MobilePrivatePublicationTasks
    private var observers = Set<AnyCancellable>()
    private var retirement: Task<Void, Never>?
    private let statusSource: @MainActor () -> MobilePrivatePublicationContext?
    private let readinessDelay: @MainActor () async throws -> Void
    private var statusReads: [UUID: Task<Void, Never>] = [:]
    static let maximumStatusReads = 32
    var pendingStatusReadCount: Int { statusReads.count }

    init(publications: MobilePrivatePublicationTasks,
         statusSource: @escaping @MainActor () -> MobilePrivatePublicationContext? = { nil },
         readinessDelay: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }) {
        self.publications = publications; self.statusSource = statusSource; self.readinessDelay = readinessDelay
    }

    /// Wait only for local command retirement. N1 can release its operation slot
    /// without publishing a changed context, so a row task cannot rely on another
    /// SwiftUI identity change. The actual read retains the strict publication fence;
    /// its result is true only when the still-current row projected that local read.
    @discardableResult
    func readStatus(presentationID: UUID,
                    report: @escaping @MainActor (Error) -> Void,
                    operation: @escaping @MainActor (MobilePrivatePublicationTasks.Admission) async throws -> Bool) -> Task<Void, Never>? {
        if let pending = statusReads[presentationID] { return pending }
        guard retirement == nil, !Task.isCancelled,
              let source = statusSource() else { return nil }
        guard statusReads.count < Self.maximumStatusReads else {
            guard !Task.isCancelled, statusSource() == source else { return nil }
            report(AccountError.busy)
            return nil
        }
        let task = Task { @MainActor in
            defer { self.statusReads.removeValue(forKey: presentationID) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            do {
                for _ in 0..<600 {
                    try Task.checkCancellation()
                    guard self.statusSource() == source else { return }
                    if let admission = self.publications.admit(), admission.context == source {
                        var completed = false, reported = false
                        if let read = self.publications.start(affectsBusy: false, report: { error in
                            reported = true; report(error)
                        }, operation: { admission in
                            do { completed = try await operation(admission) }
                            catch {
                                // status(for:) is a local read. An N1 command can
                                // start before its facade task enters currentScope.
                                let transient = error as? AccountError == .busy || error as? AccountError == .staleOperation
                                if !transient || self.publications.canPublish(admission) { throw error }
                            }
                        }) {
                            await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
                            // N1 can acquire its command slot between admission and
                            // task entry. A skipped read still needs the local wait.
                            if completed || reported { return }
                        }
                    }
                    guard ContinuousClock.now < deadline else { break }
                    try await self.readinessDelay()
                }
                guard !Task.isCancelled, self.retirement == nil, self.statusSource() == source else { return }
                report(AccountError.busy)
            } catch { /* Local cancellation has no private error projection. */ }
        }
        statusReads[presentationID] = task
        return task
    }

    func cancelStatusRead(presentationID: UUID) { statusReads[presentationID]?.cancel() }

    @discardableResult
    func run(_ action: Action,
             operation: @escaping @MainActor (MobilePrivatePublicationTasks.Admission) async throws -> Void) -> Task<Void, Never>? {
        guard self.action == nil else { return nil }
        self.action = action; self.failed = false
        let task = publications.start(affectsBusy: false, report: { [weak self] error in
            if error as? AccountError != .staleOperation, error as? AccountError != .cancelled,
               !(error is ProtectedDataAccessError) {
                self?.failed = true
            }
        }, finished: { self.action = nil }) { admission in
            try await operation(admission)
        }
        if task == nil { self.action = nil }
        return task
    }

    func invalidate() {
        failed = false
        for pending in statusReads.values { pending.cancel() }
        publications.cancel()
        guard retirement == nil else { return }
        let pendingReads = Array(statusReads.values)
        retirement = Task { @MainActor in
            for pending in pendingReads { await pending.value }
            await self.publications.cancelAndJoin()
            self.failed = false
            self.retirement = nil
            self.publications.resume()
        }
    }

    func waitUntilFinished() async { await retirement?.value }
}

#if os(iOS)
import SwiftUI

struct MobileAccountSettings: View {
    @ObservedObject var session: AccountSessionService
    var interaction: MobileAccountInteraction? = nil
    var cloudPublication: PichiCloudPublicationService? = nil
    var cloudInteraction: MobileCloudInteraction? = nil
    var privacyActivation: MobilePrivacyActivation? = nil
    var body: some View {
        Form {
            Section { MobileAccountPanel(session: session, interaction: interaction) }
            if let cloudPublication {
                Section {
                    MobileCloudSyncSettings(service: cloudPublication, session: session, interaction: cloudInteraction,
                        privacy: privacyActivation)
                }
            }
        }
            .navigationTitle(AppLocalization.text("account.title", defaultValue: "Account"))
            // Explicit like the section roots: after a profile switch the rebuilt stack starts on
            // this page, where an inherited title would resolve large and cover the first row.
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("account.settings")
            .clearsPasswordsBeforeLeaving()
    }
}

/// Reused on the Ready page without inserting or renumbering persisted setup steps.
struct MobileAccountOnboarding: View {
    @ObservedObject var session: AccountSessionService
    let continueAsGuest: @MainActor () -> Void
    let actionChanged: (Bool) -> Void
    var cloudPublication: PichiCloudPublicationService? = nil
    var privacyActivation: MobilePrivacyActivation? = nil
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.md) {
            Text(AppLocalization.text("account.onboarding.title", defaultValue: "Optional account"))
                .font(theme.typography.sectionTitle)
            MobileAccountPanel(session: session, continueAsGuest: continueAsGuest, actionChanged: actionChanged)
            if let cloudPublication {
                Divider()
                MobileCloudSyncSettings(service: cloudPublication, session: session, privacy: privacyActivation)
            }
        }.padding(16)
            .background(theme.palette.secondaryText.opacity(0.06), in: RoundedRectangle(cornerRadius: theme.metrics.corners.md))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("onboarding.account")
            .clearsPasswordsBeforeLeaving()
    }
}

extension View {
    /// iOS offers to save a password when its field leaves the screen filled, also one that was
    /// never sent. `onDisappear` comes too late for that. Put it on the page, not on the field:
    /// a row that scrolls away must keep what was typed.
    func clearsPasswordsBeforeLeaving() -> some View {
        self.background(MobileBeforeLeaving().accessibilityHidden(true))
    }
}

private struct MobileBeforeLeaving: UIViewControllerRepresentable {
    final class Controller: UIViewController {
        /// A swipe back that is given up in the middle clears the field too: iOS asks before the swipe ends.
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            var page: UIViewController = self
            while let parent = page.parent, !(parent is UINavigationController), !(parent is UITabBarController) { page = parent }
            for field in Self.passwords(in: page.view) where field.text?.isEmpty == false {
                field.text = ""
                // SwiftUI takes the empty text over like a typed one.
                field.sendActions(for: .editingChanged)
            }
        }

        private static func passwords(in view: UIView) -> [UITextField] {
            if let field = view as? UITextField { return field.isSecureTextEntry ? [field] : [] }
            return view.subviews.flatMap(self.passwords)
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_: Controller, context: Context) {}
}

/// Account operations stay separate from optional cloud consent.
private struct MobileAccountPanel: View {
    @ObservedObject var session: AccountSessionService
    @ObservedObject private var privateProfile = PrivateProfileService.shared
    var continueAsGuest: (@MainActor () -> Void)?
    var actionChanged: (Bool) -> Void
    @StateObject private var interaction: MobileAccountInteraction
    @State private var presentedProjectionRevision: UUID?
    @State private var legacyEmail = ""
    @State private var legacyPassword = ""
    @State private var confirmingLegacyLogout = false
    @State private var legacyLogoutContext: AccountContext?
    private enum LegacyField: Hashable { case email, password }
    @FocusState private var legacyFocus: LegacyField?
    @Environment(\.theme) private var theme

    init(session: AccountSessionService, interaction suppliedInteraction: MobileAccountInteraction? = nil,
         continueAsGuest: (@MainActor () -> Void)? = nil,
         actionChanged: @escaping (Bool) -> Void = { _ in }) {
        self.session = session; self.continueAsGuest = continueAsGuest
        self.actionChanged = actionChanged
        self._interaction = StateObject(wrappedValue: suppliedInteraction ?? MobileAccountInteraction(session: session,
            requireTransitionAdmission: { try PrivateProfileService.shared.requireTransitionAdmission() }))
    }

    var body: some View {
        Group {
            if session.isAwaitingProtectedData {
                Text(AppLocalization.text("account.legacy.protectedData", defaultValue: "Unlock this device to restore your account and protected recordings."))
                    .font(theme.typography.bodySmall).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account.protectedDataUnavailable")
            } else if !privateProfile.isPrivateDataVisible {
                if privateProfile.isTransitioning {
                    ProgressView(AppLocalization.text("account.state.updating", defaultValue: "Updating account"))
                        .accessibilityIdentifier("account.updating")
                } else {
                    Text(AppLocalization.text("account.profile.unavailable", defaultValue: "Account data is temporarily hidden. Finish the current recording or operation, then retry sign-out."))
                        .font(theme.typography.bodySmall).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("account.profile.hidden")
                }
                Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out")) { requestLogout() }
                    .disabled(interaction.action != nil).accessibilityIdentifier("account.signOut")
            } else if session.state == .signedIn {
                if let account = session.account, let context = session.context,
                   account.stableIdentity == context.identity, session.generation == context.generation {
                    signedIn(account, context: context)
                } else {
                    ProgressView(AppLocalization.text("account.state.updating", defaultValue: "Updating account"))
                        .accessibilityIdentifier("account.updating")
                }
            } else {
                signedOut
            }
            if let error = session.presentationError ?? interaction.error {
                Text(session.isLegacySession && error == .revocationUnavailable
                    ? AppLocalization.text("account.legacy.revocationUnavailable", defaultValue: "Signed out on this device. The server could not confirm sign-out on all devices.")
                    : AppLocalization.text("account.error.\(error.rawValue)")).font(theme.typography.bodySmall)
                    .foregroundStyle(theme.palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account.error")
            }
        }
        .onChange(of: interaction.action != nil) { _, active in actionChanged(active) }
        .onChange(of: interaction.presentationRevision) { _, _ in
            legacyFocus = nil; legacyEmail = ""; legacyPassword = ""
            confirmingLegacyLogout = false; legacyLogoutContext = nil
        }
        .onChange(of: privateProfile.projectionRevision) { _, _ in
            legacyFocus = nil; legacyEmail = ""; legacyPassword = ""; confirmingLegacyLogout = false; legacyLogoutContext = nil
            interaction.privateProjectionDidChange()
        }
        .onChange(of: privateProfile.isPrivateDataVisible) { _, visible in
            if !visible { legacyFocus = nil; legacyEmail = ""; legacyPassword = ""; confirmingLegacyLogout = false; legacyLogoutContext = nil }
            interaction.privateProjectionDidChange()
        }
        .onAppear { presentedProjectionRevision = privateProfile.projectionRevision }
        .onChange(of: session.generation) { _, _ in
            legacyFocus = nil; legacyEmail = ""; legacyPassword = ""; confirmingLegacyLogout = false; legacyLogoutContext = nil
        }
        .confirmationDialog(AppLocalization.text("account.legacy.logoutTitle", defaultValue: "Sign out on all devices?"),
                            isPresented: $confirmingLegacyLogout, titleVisibility: .visible) {
            Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out"), role: .destructive) {
                guard let expected = legacyLogoutContext, session.context == expected,
                      session.generation == expected.generation else { return }
                legacyLogoutContext = nil; interaction.logout()
            }
        } message: {
            Text(AppLocalization.text("account.legacy.logoutWarning", defaultValue: "Signing out ends your account sessions on every device, including the web app."))
        }
        .onDisappear {
            legacyFocus = nil; legacyEmail = ""; legacyPassword = ""
            // N2 can conceal/remove this presentation during the command's own
            // admission. That is not a user request to cancel authentication.
            interaction.cancelOwnedSignInOnDisappear(
                profileBoundaryChanged: presentedProjectionRevision != privateProfile.projectionRevision)
        }
    }

    private func requestLogout() {
        if session.isLegacySession, let context = session.context {
            legacyLogoutContext = context; confirmingLegacyLogout = true
        } else { interaction.logout() }
    }

    @ViewBuilder private var signedOut: some View {
        Text(AppLocalization.text("account.guest.explanation", defaultValue: "Sign-in is optional. You can record and export without an account."))
            .font(theme.typography.bodySmall).fixedSize(horizontal: false, vertical: true)
        if session.state == .signingIn {
            ProgressView(AppLocalization.text("account.state.signingIn", defaultValue: "Signing in"))
                .accessibilityIdentifier("account.signingIn")
            Button(AppLocalization.text("account.action.cancelSignIn", defaultValue: "Cancel sign-in")) { interaction.cancelSignIn() }
                .disabled(interaction.action == .cancel || interaction.action == .guest)
                .accessibilityIdentifier("account.cancelSignIn")
        } else if session.isConfigured {
            if session.isLegacySession {
                if let destination = session.legacyConfiguration?.apiBaseURL.host {
                    Text(verbatim: destination).font(theme.typography.captionStrong)
                        .accessibilityIdentifier("account.legacy.destination")
                }
                TextField(AppLocalization.text("account.legacy.email", defaultValue: "Email"), text: $legacyEmail,
                          prompt: Text(AppLocalization.text("account.legacy.email", defaultValue: "Email"))
                            .foregroundStyle(theme.palette.secondaryText))
                    .textContentType(.username).keyboardType(.emailAddress)
                    .focused($legacyFocus, equals: .email)
                    .submitLabel(.next).onSubmit { legacyFocus = .password }
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(!interaction.canSignIn).accessibilityIdentifier("account.legacy.email")
                SecureField(AppLocalization.text("account.legacy.password", defaultValue: "Password"), text: $legacyPassword,
                            prompt: Text(AppLocalization.text("account.legacy.password", defaultValue: "Password"))
                                .foregroundStyle(theme.palette.secondaryText))
                    .textContentType(.password).focused($legacyFocus, equals: .password)
                    .submitLabel(.done).onSubmit { legacyFocus = nil }
                    .disabled(!interaction.canSignIn)
                    .accessibilityIdentifier("account.legacy.password")
                Text(AppLocalization.text("account.legacy.sessionOnly", defaultValue: "Your password is used only to sign in. This device stores your session securely."))
                    .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(AppLocalization.text(session.state == .reauthenticationRequired ? "account.action.reauthenticate" : "account.action.signIn",
                defaultValue: session.state == .reauthenticationRequired ? "Sign in again" : "Sign in")) {
                    if session.isLegacySession {
                        let email = legacyEmail.trimmingCharacters(in: .whitespacesAndNewlines), password = legacyPassword
                        legacyFocus = nil; legacyPassword = ""
                        interaction.signIn(email: email, password: password)
                    } else { interaction.signIn() }
                }
                .disabled(!interaction.canSignIn || (session.isLegacySession && (legacyEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || legacyPassword.isEmpty)))
                .accessibilityIdentifier("account.signIn")
            if !session.isSignInAvailable {
                Text(AppLocalization.text("account.unavailable", defaultValue: "Sign-in is not available yet. You can continue using this device."))
                    .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    .accessibilityIdentifier("account.unavailable")
            }
            if session.state == .reauthenticationRequired || (session.presentationError != nil && !session.isSignInAvailable) {
                Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out")) { requestLogout() }
                    .disabled(interaction.action != nil).accessibilityIdentifier("account.signOut")
            }
        }
        if let continueAsGuest {
            Button(AppLocalization.text("account.action.guest", defaultValue: "Continue as guest")) { interaction.continueAsGuest(continueAsGuest) }
                .disabled(interaction.action != nil && interaction.action != .signIn && interaction.action != .switchPerson)
                .accessibilityIdentifier("account.continueAsGuest")
        }
    }

    @ViewBuilder private func signedIn(_ account: AccountSnapshot, context: AccountContext) -> some View {
        HStack(alignment: .center, spacing: theme.metrics.spacing.sm) {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                Text(account.account.displayName).font(theme.typography.bodyStrong)
                    .fixedSize(horizontal: false, vertical: true)
                if let email = account.account.email, !email.isEmpty, email != account.account.displayName {
                    Text(email).font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine).accessibilityIdentifier("account.displayName")
            Spacer(minLength: theme.metrics.spacing.sm)
            Menu {
                Button(AppLocalization.text("account.action.switchPerson", defaultValue: "Switch account")) {
                    guard session.isCurrent(context) else { return }
                    interaction.switchPerson()
                }.accessibilityIdentifier("account.switchPerson")
                Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out"), role: .destructive) {
                    guard session.isCurrent(context) else { return }
                    requestLogout()
                }.accessibilityIdentifier("account.signOut")
            } label: {
                Image(systemName: "ellipsis.circle").font(theme.typography.bodyStrong)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(AppLocalization.text("account.actions", defaultValue: "Account actions"))
            .accessibilityIdentifier("account.actions")
            .disabled(interaction.action != nil || !session.isSignInAvailable || !session.isCurrent(context))
            .id(privateProfile.projectionRevision)
        }
        if session.isCheckingAdmittedAccount {
            ProgressView(AppLocalization.text("account.state.updating", defaultValue: "Updating account"))
                .accessibilityIdentifier("account.updating")
        } else if session.isAwaitingLegacyServerValidation {
            Text(AppLocalization.text("account.legacy.offline", defaultValue: "Offline. Your account will be checked again before anything is sent."))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("account.legacy.offline")
        }
        if !account.organizations.allSatisfy({ $0.workspaces.isEmpty })
            || (session.isLegacySession && account.organizations.contains(where: { $0.id != account.activeOrganizationID })) {
            workspacePicker(account, context: context)
        }
        if account.organizations.allSatisfy({ $0.workspaces.isEmpty }) {
            Text(AppLocalization.text("account.workspace.empty", defaultValue: "No workspaces are available for this account. You can continue recording on this device."))
                .font(theme.typography.bodySmall).accessibilityIdentifier("account.workspaces.empty")
        }
        if interaction.action != nil, !session.isCheckingAdmittedAccount {
            ProgressView(AppLocalization.text("account.state.updating", defaultValue: "Updating account"))
                .accessibilityIdentifier("account.updating")
        }
    }

    private func workspacePicker(_ account: AccountSnapshot, context: AccountContext) -> some View {
        let selectedOrganization = account.organizations.first(where: { $0.id == context.organizationID })
        let selected = selectedOrganization?.workspaces.first(where: { $0.id == context.workspaceID })
        let name = selected?.name ?? AppLocalization.text("account.workspace.choose", defaultValue: "Choose a workspace")
        return Menu {
            workspaceChoices(account, context: context)
        } label: {
            HStack(spacing: theme.metrics.spacing.sm) {
                VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                    Text(AppLocalization.text("account.workspace.title", defaultValue: "Workspace"))
                        .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    Text(verbatim: name).font(theme.typography.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("account.workspace.selected")
                }
                Spacer(minLength: theme.metrics.spacing.sm)
                Image(systemName: "chevron.up.chevron.down")
                    .font(theme.typography.captionStrong).foregroundStyle(theme.palette.secondaryText)
            }
            .foregroundStyle(theme.palette.primaryText)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .accessibilityLabel(AppLocalization.text("account.workspace.title", defaultValue: "Workspace"))
        .accessibilityValue(Text(verbatim: name))
        .accessibilityIdentifier("account.workspace.selector")
        .disabled(interaction.action != nil || !session.isSignInAvailable || !session.isCurrent(context))
        .id(privateProfile.projectionRevision)
    }

    @ViewBuilder private func workspaceChoices(_ account: AccountSnapshot, context: AccountContext) -> some View {
        ForEach(account.organizations, id: \.id) { organization in
            Section {
                if session.isLegacySession && account.activeOrganizationID != organization.id {
                    Button(AppLocalization.text("account.legacy.chooseOrganization", defaultValue: "Choose this organization")) {
                        guard session.isCurrent(context) else { return }
                        interaction.selectLegacyOrganization(organization.id)
                    }.disabled(interaction.action != nil || !session.isCurrent(context))
                        .accessibilityIdentifier("account.organization.\(organization.id)")
                }
                ForEach(organization.workspaces, id: \.id) { workspace in
                    let selected = context.organizationID == organization.id && context.workspaceID == workspace.id
                    Button {
                        guard session.isCurrent(context) else { return }
                        interaction.selectWorkspace(organizationID: organization.id, workspaceID: workspace.id)
                    } label: {
                        if selected {
                            Label { Text(verbatim: workspace.name) } icon: { Image(systemName: "checkmark") }
                        } else { Text(verbatim: workspace.name) }
                    }
                        .disabled(interaction.action != nil || !session.isSignInAvailable || !session.isCurrent(context)
                            || (session.isLegacySession && account.activeOrganizationID != organization.id))
                        .accessibilityIdentifier("account.workspace.\(organization.id).\(workspace.id)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            } header: { Text(verbatim: organization.name) }
        }
    }
}

/// A window retains only UI commands and sanitized errors. It registers with the
/// existing profile owner, and receives the same facade instance as every other view.
extension MobileCloudInteraction: PrivateProfileTransitionParticipant {
    convenience init(session: AccountSessionService, profiles: PrivateProfileService = .shared) {
        // Freeze the presenting view's owner. A delayed A control must never capture
        // B's current scope at click time, especially for facade-wide pause or OFF.
        let presentedProfile = PrivateProfileStorage.current
        let presentedRevision = profiles.projectionRevision
        let source: @MainActor () -> MobilePrivatePublicationContext? = {
            guard PrivateProfileStorage.current == presentedProfile,
                  profiles.projectionRevision == presentedRevision,
                  profiles.isPrivateDataVisible, !profiles.isTransitioning,
                  PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(presentedProfile),
                  let context = presentedProfile.context, !presentedProfile.isGuest,
                  session.context == context, session.generation == context.generation,
                  session.state == .signedIn else { return nil }
            return .init(profile: presentedProfile, projectionRevision: presentedRevision)
        }
        let jobs = MobilePrivatePublicationTasks(capture: {
            let profile = PrivateProfileStorage.current
            guard profile == presentedProfile, profiles.projectionRevision == presentedRevision,
                  profiles.isPrivateDataVisible, !profiles.isTransitioning,
                  PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile),
                  let context = profile.context, session.isCurrent(context), !profile.isGuest else { return nil }
            return .init(profile: profile, projectionRevision: profiles.projectionRevision)
        }, validate: { token in
            token.profile == presentedProfile && token.projectionRevision == presentedRevision
                && profiles.isPrivateDataVisible && !profiles.isTransitioning
                && profiles.projectionRevision == token.projectionRevision
                && PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(token.profile)
                && PrivateProfileStorage.current == token.profile
                && token.profile.context.map { session.isCurrent($0) } == true
        })
        self.init(publications: jobs, statusSource: source)
        profiles.register(self)
        profiles.$projectionRevision.dropFirst().sink { [weak self] _ in self?.invalidate() }.store(in: &observers)
        profiles.$isPrivateDataVisible.dropFirst().sink { [weak self] visible in
            if !visible { self?.invalidate() }
        }.store(in: &observers)
    }

    func prepareForPrivateProfileTransition() async throws {
        invalidate()
        await waitUntilFinished()
    }
}

/// All text is shared catalog copy. Server prose and opaque receipt IDs never reach UI.
nonisolated enum MobileCloudCopy {
    static func text(_ suffix: String) -> String { AppLocalization.text("cloud." + suffix) }
    static func availability(_ value: PichiCloudPublicationAvailability) -> String {
        text("availability." + value.rawValue)
    }
    static func pause(_ value: PichiPublicationPauseReason) -> String { text("pause." + value.rawValue) }
    static func lines(_ value: PichiCloudPublicationStatus) -> [String] {
        switch value {
        case .localOnly: return [text("status.localOnly")]
        case .waitingForSource: return [text("status.waitingForSource")]
        case .withheld(let reason): return [text("status.withheld"), text("withheld." + reason.rawValue)]
        case .queued: return [text("status.queued")]
        case .sending: return [text("status.sending")]
        case .retryScheduled(let date, _):
            return [AppLocalization.format("cloud.status.retryScheduled",
                date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))]
        case .paused(let reason, _): return [pause(reason)]
        case .accepted(let receipt):
            return [text(receipt.analysisState == .draft ? "analysis.draft" : "status.accepted")]
        case .acceptedNeedsReview(let receipt, let reason):
            return [text(receipt.analysisState == .draft ? "analysis.draft" : "status.accepted"), pause(reason)]
        case .conflict: return [text("pause.sourceConflict")]
        }
    }
    static func canUseNetwork(_ value: PichiCloudPublicationSnapshot) -> Bool {
        value.cloudSyncEnabled && (value.availability == .ready || value.availability == .paused)
    }
}

/// How iOS presents the shared recording action table. The table chooses the action; a scheduled
/// Retry is also shown before its time, disabled. iOS saves free drafts only: a saved draft has no
/// server analysis to refresh, so an accepted recording has no control.
nonisolated enum MobileCloudRecordingControl: Equatable {
    case send
    case retry(waitsUntil: Date?)

    static func control(for status: PichiCloudPublicationStatus, now: Date = Date()) -> Self? {
        switch PichiCloudPublicationActionPolicy.action(for: status, now: now) {
        case .send: return .send
        case .retry:
            if case let .retryScheduled(date, _) = status, date > now { return .retry(waitsUntil: date) }
            return .retry(waitsUntil: nil)
        case .reconcile, nil: return nil
        }
    }

    /// The instant the control of `status` next changes with time alone: the shared table's
    /// Retry window opening, or a shown scheduled Retry becoming enabled.
    static func nextChange(for status: PichiCloudPublicationStatus, after now: Date) -> Date? {
        var enabled: Date?
        if case let .retry(waitsUntil) = Self.control(for: status, now: now) { enabled = waitsUntil }
        return [PichiCloudPublicationActionPolicy.nextChange(for: status, after: now), enabled].compactMap { $0 }.min()
    }
}

struct MobileCloudSyncSettings: View {
    @ObservedObject var service: PichiCloudPublicationService
    @ObservedObject var session: AccountSessionService
    @ObservedObject private var profiles = PrivateProfileService.shared
    @StateObject private var interaction: MobileCloudInteraction
    @StateObject private var sharing = MobileCloudSharingRequest()
    @State private var showsDetails = false
    @State private var asksForCleanup = false
    @State private var cleanupFailed = false
    private let privacy: MobilePrivacyActivation?
    @Environment(\.theme) private var theme

    init(service: PichiCloudPublicationService, session: AccountSessionService,
         interaction supplied: MobileCloudInteraction? = nil, privacy: MobilePrivacyActivation? = nil) {
        self.service = service; self.session = session; self.privacy = privacy
        self._interaction = StateObject(wrappedValue: supplied ?? MobileCloudInteraction(session: session))
    }

    var body: some View {
        if interaction.publications.admit() != nil {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.md) {
                Toggle(MobileCloudCopy.text("draft.title"), isOn: Binding(
                    get: { service.snapshot.cloudSyncEnabled },
                    set: { enabled in
                        if enabled, service.isLegacySession, let privacy, !privacy.isRequested { asksForCleanup = true }
                        else { requestDelivery(enabled) }
                    }))
                    .disabled(isBusy || unavailable)
                    .accessibilityIdentifier("cloud.sync.toggle")
                Text(MobileCloudCopy.text("draft.summary"))
                    .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cloud.sync.summary")
                Text(availabilityText)
                    .font(theme.typography.bodySmall).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cloud.sync.availability")
                if isBusy {
                    ProgressView().accessibilityIdentifier("cloud.sync.progress")
                } else if service.snapshot.availability == .storageUnavailable {
                    Button(MobileCloudCopy.text("action.recover")) {
                        requestDelivery(service.snapshot.cloudSyncEnabled)
                    }.accessibilityIdentifier("cloud.sync.recover")
                    Text(MobileCloudCopy.text("storageRecovery"))
                        .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                } else if service.snapshot.cloudSyncEnabled && service.snapshot.availability == .paused {
                    Button(MobileCloudCopy.text("action.resume")) { command(.resume) { try await service.resume() } }
                        .accessibilityIdentifier("cloud.sync.resume")
                }
                if let privacy, service.isLegacySession {
                    MobileDraftsCleanupNotice(activation: privacy, deliveryEnabled: service.snapshot.cloudSyncEnabled,
                        failed: cleanupFailed)
                }
                if interaction.failed && !cleanupFailed { cloudFailure }
                DisclosureGroup(isExpanded: $showsDetails) {
                    syncDetails
                } label: {
                    Text(AppLocalization.text("cloud.details", defaultValue: "Details"))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        .accessibilityIdentifier("cloud.sync.details.toggle")
                }
                .font(theme.typography.bodySmall)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("cloud.sync.details")
            }
            .foregroundStyle(theme.palette.primaryText)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("cloud.sync.settings")
            .onChange(of: profiles.projectionRevision) { _, _ in
                showsDetails = false; asksForCleanup = false; cleanupFailed = false; sharing.isAsking = false
            }
            .alert(AppLocalization.text("Turn on data cleanup?"), isPresented: $asksForCleanup) {
                Button(AppLocalization.text("Turn on both")) { requestDelivery(true) }
                    .accessibilityIdentifier("cloud.sync.cleanup.confirm")
                Button(AppLocalization.text("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalization.text("Drafts can be sent to your account only while data cleanup is on. It removes personal data from new transcripts on this device. The cleanup model may need to download first."))
            }
            .sheet(isPresented: $sharing.isAsking) {
                MobileCloudSharingConsentSheet(host: service.legacyDestinationURL?.host ?? "",
                    agree: { sharing.agree(deliver: setDelivery) },
                    decline: { sharing.isAsking = false })
            }
        }
    }

    @ViewBuilder private var syncDetails: some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
            if service.isLegacySession, let host = service.legacyDestinationURL?.host {
                LabeledContent(MobileCloudCopy.text("automatic.destination")) {
                    Text(verbatim: host).font(theme.typography.captionStrong)
                }.accessibilityIdentifier("cloud.automatic.destination")
            }
            Text(MobileCloudCopy.text(service.isLegacySession ? "automatic.details" : "consent"))
            if service.isLegacySession {
                Text(AppLocalization.text("cloud.protectionSettings", defaultValue: "Recording protection settings are in Privacy."))
                Text(MobileCloudCopy.text("automatic.runtime"))
            }
            Text(MobileCloudCopy.text("history"))
            if service.snapshot.cloudSyncEnabled && service.snapshot.availability == .ready {
                Button(MobileCloudCopy.text("action.pause")) { command(.pause) { await service.pause() } }
                    .accessibilityIdentifier("cloud.sync.pause")
            }
        }
        .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud.sync.details.content")
    }

    private var availabilityText: String {
        if service.snapshot.availability == .unconfigured, session.isConfigured, let context = session.context {
            if context.organizationID == nil || context.workspaceID == nil {
                if session.account?.organizations.allSatisfy({ $0.workspaces.isEmpty }) == true {
                    return AppLocalization.text("cloud.workspaceUnavailable", defaultValue: "No workspace is available.")
                }
                return AppLocalization.text("account.workspace.choose", defaultValue: "Choose a workspace")
            }
            return AppLocalization.text("cloud.preparing", defaultValue: "Preparing sync…")
        }
        if !service.snapshot.cloudSyncEnabled,
           service.snapshot.availability == .ready || service.snapshot.availability == .paused {
            if service.snapshot.needsSharingReview { return MobileCloudCopy.text("sharing.reviewNeeded") }
            return AppLocalization.text("cloud.automatic.off", defaultValue: "Automatic sending is off.")
        }
        return MobileCloudCopy.availability(service.snapshot.availability)
    }

    private var isBusy: Bool { interaction.action != nil || service.snapshot.availability == .pausing }
    private var unavailable: Bool {
        guard let context = session.context, context.organizationID != nil, context.workspaceID != nil else { return true }
        switch service.snapshot.availability {
        case .unconfigured, .signedOut, .profileUnavailable, .protectedDataUnavailable: return true
        default: return false
        }
    }
    private var cloudFailure: some View {
        Text(MobileCloudCopy.text("commandFailed")).font(theme.typography.bodySmall)
            .foregroundStyle(theme.palette.warning).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("cloud.sync.error")
    }
    private func requestDelivery(_ enabled: Bool) {
        sharing.setEnabled(enabled, service: service, deliver: setDelivery)
    }
    private func setDelivery(_ enabled: Bool, acceptedDisclosure: Int?) {
        cleanupFailed = false
        command(.toggle(enabled)) {
            guard enabled, service.isLegacySession, let privacy else {
                return try await service.setCloudSyncEnabled(enabled, acceptedDisclosure: acceptedDisclosure)
            }
            do {
                try await privacy.enable(requiredBy: {
                    try await service.setCloudSyncEnabled(true, acceptedDisclosure: acceptedDisclosure)
                })
            }
            catch MeetingProcessingError.modelUnavailable {
                cleanupFailed = true
                throw MeetingProcessingError.modelUnavailable
            }
        }
    }
    private func command(_ action: MobileCloudInteraction.Action, operation: @escaping @MainActor () async throws -> Void) {
        interaction.run(action) { _ in try await operation() }
    }
}

/// Why automatic drafts and data cleanup depend on each other, shown only when it matters.
private struct MobileDraftsCleanupNotice: View {
    @ObservedObject var activation: MobilePrivacyActivation
    let deliveryEnabled: Bool
    let failed: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        if activation.isPreparing {
            Text(AppLocalization.text("Enabling data cleanup…"))
                .font(theme.typography.caption).accessibilityIdentifier("cloud.sync.cleanup.preparing")
        } else if failed {
            Text(AppLocalization.text("Data cleanup could not be turned on, so saving drafts stays off."))
                .font(theme.typography.bodySmall).foregroundStyle(theme.palette.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cloud.sync.cleanup.failed")
        } else if deliveryEnabled && !activation.isRequested {
            Text(AppLocalization.text("Recording cannot start while data cleanup is off."))
                .font(theme.typography.bodySmall).foregroundStyle(theme.palette.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cloud.sync.cleanup.required")
            Button(AppLocalization.text("Turn on data cleanup")) { activation.setEnabled(true) }
                .accessibilityIdentifier("cloud.sync.cleanup.enable")
        }
    }
}

/// Privacy controls use the same profile-bound settings and publication commands as Account.
/// Encryption is a future-capture choice; publication consent remains an explicit Account action.
struct MobileRecordingDataControls: View {
    @ObservedObject var session: AccountSessionService
    var service: PichiCloudPublicationService?
    var interaction: MobileCloudInteraction?
    var settings: SettingsStore = .shared
    @ObservedObject var profiles: PrivateProfileService = .shared
    @Environment(\.theme) private var theme

    var body: some View {
        if let service {
            MobileCloudRetentionControls(service: service, session: session, interaction: interaction,
                settings: settings, profiles: profiles)
        } else {
            MobileRecordingEncryptionControl(requiresEncryptionForSync: false, isGuest: session.context == nil,
                settings: settings, profiles: profiles)
            Toggle(AppLocalization.text("recording.deletion.title"), isOn: .constant(false))
                .disabled(true).accessibilityIdentifier("cloud.automatic.deleteLocal")
            Text(AppLocalization.text("recording.deletion.accountRequired"))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MobileRecordingEncryptionControl: View {
    let requiresEncryptionForSync: Bool
    let isGuest: Bool
    @StateObject private var settings: SettingsStore
    @ObservedObject var profiles: PrivateProfileService
    private let profile: PrivateProfileSnapshot
    private let projectionRevision: UUID
    @Environment(\.theme) private var theme

    init(requiresEncryptionForSync: Bool, isGuest: Bool, settings: SettingsStore,
         profiles: PrivateProfileService) {
        self.requiresEncryptionForSync = requiresEncryptionForSync; self.isGuest = isGuest
        self._settings = StateObject(wrappedValue: settings.boundToCurrentPrivateProfile())
        self.profiles = profiles; self.profile = PrivateProfileStorage.current
        self.projectionRevision = profiles.projectionRevision
    }

    var body: some View {
        Toggle(AppLocalization.text("recording.protection.title"), isOn: Binding(
            get: { requiresEncryptionForSync || settings.meetingEncryptLocalRecordings },
            set: { enabled in
                guard !requiresEncryptionForSync, profiles.isPrivateDataVisible, !profiles.isTransitioning,
                      profiles.projectionRevision == projectionRevision,
                      PrivateProfileStorage.acceptsNewWork,
                      PrivateProfileStorage.current == profile, PrivateProfileStorage.isReadable(profile) else { return }
                settings.meetingEncryptLocalRecordings = enabled
            }))
            .disabled(requiresEncryptionForSync || !profiles.isPrivateDataVisible || profiles.isTransitioning
                || !PrivateProfileStorage.acceptsNewWork)
            .accessibilityIdentifier("privacy.encryptLocalRecordings")
        Text(AppLocalization.text(isGuest ? "recording.protection.guestDescription" : "recording.protection.description"))
            .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        if requiresEncryptionForSync {
            Text(AppLocalization.text("recording.protection.requiredForSync"))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("privacy.encryption.requiredForSync")
        }
        if isGuest {
            Text(AppLocalization.text("recording.protection.guest"))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MobileCloudRetentionControls: View {
    @ObservedObject var service: PichiCloudPublicationService
    @ObservedObject var session: AccountSessionService
    @ObservedObject var profiles: PrivateProfileService
    let settings: SettingsStore
    @StateObject private var interaction: MobileCloudInteraction
    @Environment(\.theme) private var theme

    init(service: PichiCloudPublicationService, session: AccountSessionService,
         interaction supplied: MobileCloudInteraction?, settings: SettingsStore,
         profiles: PrivateProfileService) {
        self.service = service; self.session = session; self.settings = settings; self.profiles = profiles
        self._interaction = StateObject(wrappedValue: supplied ?? MobileCloudInteraction(session: session))
    }

    var body: some View {
        MobileRecordingEncryptionControl(
            requiresEncryptionForSync: service.isLegacySession && service.snapshot.cloudSyncEnabled,
            isGuest: session.context == nil, settings: settings, profiles: profiles)
        Toggle(AppLocalization.text("recording.deletion.title"), isOn: Binding(
            get: { service.snapshot.deleteLocalAfterAcceptance },
            set: { enabled in
                guard !unavailable else { return }
                interaction.run(.retention(enabled)) { _ in
                    try await service.setDeleteLocalAfterAcceptance(enabled)
                }
            }))
            .disabled(unavailable || interaction.action != nil || service.snapshot.availability == .pausing)
            .accessibilityIdentifier("cloud.automatic.deleteLocal")
        Text(AppLocalization.text("recording.deletion.description"))
            .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        if unavailable {
            Text(AppLocalization.text("recording.deletion.accountRequired"))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        } else if !service.snapshot.cloudSyncEnabled {
            Text(AppLocalization.text("recording.deletion.syncDisabled"))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if interaction.action != nil {
            ProgressView().accessibilityIdentifier("privacy.retention.progress")
        }
        if interaction.failed {
            Text(MobileCloudCopy.text("commandFailed"))
                .font(theme.typography.bodySmall).foregroundStyle(theme.palette.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("privacy.retention.error")
        }
    }

    private var unavailable: Bool {
        guard profiles.isPrivateDataVisible, !profiles.isTransitioning,
              PrivateProfileStorage.acceptsNewWork,
              let context = session.context, context.organizationID != nil, context.workspaceID != nil,
              session.isCurrent(context) else { return true }
        switch service.snapshot.availability {
        case .unconfigured, .signedOut, .profileUnavailable, .protectedDataUnavailable, .storageUnavailable: return true
        default: return false
        }
    }
}

/// A view can outlive its visible pixels during cleanup. Keep its loaded receipt
/// projection in the existing synchronous profile boundary so concealment erases
/// it immediately; the window's publication jobs separately join the caller.
@MainActor private final class MobileCloudRecordingProjection: ObservableObject, PrivateProfileTransitionParticipant {
    @Published var loaded: (context: MobilePrivatePublicationContext, status: PichiCloudPublicationStatus)?
    @Published var loadFailed = false
    private var observers = Set<AnyCancellable>()

    init(profiles: PrivateProfileService = .shared) {
        profiles.register(self)
        profiles.$projectionRevision.dropFirst().sink { [weak self] _ in self?.clear() }.store(in: &observers)
        profiles.$isPrivateDataVisible.dropFirst().sink { [weak self] visible in
            if !visible { self?.clear() }
        }.store(in: &observers)
    }

    private func clear() { loaded = nil; loadFailed = false }
    func prepareForPrivateProfileTransition() async throws { clear() }
}

/// A visible known recording can load its own status once. Analysis polling belongs
/// exclusively to the facade; cache absence never means that an upload is local-only.
struct MobileCloudRecordingStatus: View {
    @ObservedObject var service: PichiCloudPublicationService
    @ObservedObject var interaction: MobileCloudInteraction
    let recordingID: MeetingSessionID
    var showsActions = false
    /// Without a workspace every recording is on this device only. A list does not repeat that under each of them.
    var isInList = false
    /// The wall clock the recording actions are evaluated at, the one the outbox store checks.
    var now: () -> Date = Date.init
    @Environment(\.theme) private var theme
    @StateObject private var projection = MobileCloudRecordingProjection()
    @State private var statusPresentationID = UUID()
    /// Changes when a shown action changes with time or the system clock changes, so the actions
    /// are evaluated again. Never the evaluation instant: that is `now()`, the store's wall clock.
    @State private var actionClock = Date()

    var body: some View {
        Group {
            if let admission = interaction.publications.admit(),
               case let status = service.snapshot.items[recordingID] ?? currentLoaded(admission.context),
               !isInList || !isLocalOnly || status != nil {
                VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                    if let status {
                        let lines = MobileCloudCopy.lines(status)
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Text(line).font(index == 0 ? theme.typography.captionStrong : theme.typography.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if showsActions { actions(status) }
                    } else {
                        // Without a configured workspace nothing is checked; the meeting is simply on this device.
                        Text(MobileCloudCopy.text(isLocalOnly ? "status.localOnly"
                            : projection.loadFailed ? "status.unavailable" : "status.loading"))
                            .font(theme.typography.caption).fixedSize(horizontal: false, vertical: true)
                        if showsActions && projection.loadFailed && canLoad {
                            Button(MobileCloudCopy.text("action.refresh")) { _ = loadStatus() }
                                .disabled(interaction.action != nil)
                        }
                    }
                    if showsActions && interaction.failed {
                        Text(MobileCloudCopy.text("commandFailed")).font(theme.typography.caption)
                            .foregroundStyle(theme.palette.warning)
                    }
                }.foregroundStyle(theme.palette.secondaryText)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("cloud.recording.\(recordingID)")
            }
        }
        .task(id: canLoad) {
            guard canLoad else {
                interaction.cancelStatusRead(presentationID: statusPresentationID)
                return
            }
            let pending = loadStatus()
            await withTaskCancellationHandler { await pending?.value } onCancel: { pending?.cancel() }
        }
        .task(id: [actionWake ?? .distantPast, actionClock]) {
            guard let wake = actionWake else { return }
            try? await Task.sleep(for: .seconds(max(0, wake.timeIntervalSince(now()))))
            if !Task.isCancelled { actionClock = Date() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in actionClock = Date() }
        .onDisappear { interaction.cancelStatusRead(presentationID: statusPresentationID) }
    }

    /// The instant a shown status's actions change without any other change, if they will.
    private var actionWake: Date? {
        guard showsActions, let status = service.snapshot.items[recordingID] ?? projection.loaded?.status else { return nil }
        return MobileCloudRecordingControl.nextChange(for: status, after: now())
    }
    private var canLoad: Bool {
        switch service.snapshot.availability {
        case .unconfigured, .signedOut, .profileUnavailable, .pausing, .protectedDataUnavailable: return false
        default: return true
        }
    }
    private var isLocalOnly: Bool {
        service.snapshot.availability == .unconfigured || service.snapshot.availability == .signedOut
    }
    private func currentLoaded(_ context: MobilePrivatePublicationContext) -> PichiCloudPublicationStatus? {
        projection.loaded?.context == context ? projection.loaded?.status : nil
    }
    @discardableResult private func loadStatus() -> Task<Void, Never>? {
        interaction.cancelStatusRead(presentationID: statusPresentationID)
        statusPresentationID = UUID()
        guard canLoad else { return nil }
        projection.loadFailed = false
        return interaction.readStatus(presentationID: statusPresentationID, report: { _ in projection.loadFailed = true }) { admission in
            let status = try await service.status(for: recordingID)
            guard interaction.publications.canPublish(admission) else { return false }
            projection.loaded = (admission.context, status)
            return true
        }
    }
    @ViewBuilder private func actions(_ status: PichiCloudPublicationStatus) -> some View {
        if MobileCloudCopy.canUseNetwork(service.snapshot) {
            switch MobileCloudRecordingControl.control(for: status, now: now()) {
            case .send:
                cloudButton("action.send", action: .send(recordingID)) { try await service.send(recordingID) }
            case .retry(let waitsUntil):
                cloudButton("action.retry", action: .retry(recordingID)) { try await service.retry(recordingID) }
                    .disabled(waitsUntil != nil)
            case nil: EmptyView()
            }
        }
    }
    private func cloudButton(_ key: String, action: MobileCloudInteraction.Action,
                             operation: @escaping @MainActor () async throws -> Void) -> some View {
        Button(MobileCloudCopy.text(key)) { interaction.run(action) { _ in try await operation() } }
            .disabled(interaction.action != nil)
            .accessibilityIdentifier("cloud.recording.action.\(recordingID)")
    }
}
#endif
