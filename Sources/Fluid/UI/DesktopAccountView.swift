import SwiftUI

/// Form state belongs to one visible profile. Only the account service owns the session.
struct DesktopAccountSignInFields {
    var email = ""
    var password = ""

    var canSubmit: Bool {
        !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    mutating func take() -> (email: String, password: String)? {
        guard canSubmit else { return nil }
        defer { self = Self() }
        return (email.trimmingCharacters(in: .whitespacesAndNewlines), password)
    }
}

/// Desktop presentation of the composition-owned account service. Session persistence and profile changes stay in the service.
struct DesktopAccountView: View {
    @ObservedObject var account: AccountSessionService
    @ObservedObject var publication: PichiCloudPublicationService
    let signOut: () async -> Void
    @ObservedObject var profiles: PrivateProfileService = .shared
    var onActivityChanged: (Bool) -> Void = { _ in }

    @Environment(\.theme) private var theme
    @State private var operationID: UUID?
    @State private var isCancelling = false
    @State private var actionError: AccountError?
    @State private var actionErrorGeneration: UUID?
    @State private var cloudIsWorking = false
    @State private var fields = DesktopAccountSignInFields()

    private enum Action {
        case signIn, signOut, switchPerson
        case legacySignIn(email: String, password: String)
        case workspace(organizationID: String, workspaceID: String, context: AccountContext)
    }

    private var isWorking: Bool { self.operationID != nil || self.isCancelling || self.cloudIsWorking }

    private var hasVisibleAccountProjection: Bool {
        DesktopAccountProjection.isVisible(account: self.account,
                                           isPrivateDataVisible: self.profiles.isPrivateDataVisible,
                                           isTransitioning: self.profiles.isTransitioning)
    }

    var body: some View {
        // Actions from a fading or retained menu cannot target a newer account generation.
        let generation = self.account.generation
        let projectionRevision = self.profiles.projectionRevision
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            Label(AppLocalization.text("account.title", defaultValue: "Account"), systemImage: "person.crop.circle")
                .font(self.theme.typography.sectionTitle)
                .foregroundStyle(self.theme.palette.primaryText)

            self.identity
            if self.hasVisibleAccountProjection, self.account.state == .signedIn,
               let snapshot = self.account.account, let context = self.account.context {
                self.workspacePicker(snapshot: snapshot, context: context, projectionRevision: projectionRevision)
            }

            if let error = self.visibleError {
                FluidWarningLabel(AppLocalization.text("account.error.\(error.rawValue)"))
                    .accessibilityIdentifier("account.error")
            }

            self.actions(generation: generation, projectionRevision: projectionRevision)

            Text(AppLocalization.text("account.history.local", defaultValue: "Signing in does not upload existing recordings."))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            DesktopCloudPublicationView(publication: self.publication, account: self.account,
                                        profiles: self.profiles, onActivityChanged: { self.cloudIsWorking = $0 })
                .disabled(self.operationID != nil || self.isCancelling)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account.panel")
        .onChange(of: self.isWorking) { _, value in self.onActivityChanged(value) }
        .onChange(of: self.account.generation) { _, _ in
            self.fields = .init()
            self.actionError = nil
            self.actionErrorGeneration = nil
        }
        .onChange(of: self.profiles.projectionRevision) { _, _ in
            self.fields = .init()
            self.actionError = nil
            self.actionErrorGeneration = nil
        }
        .onDisappear {
            self.fields = .init()
            self.onActivityChanged(false)
        }
    }

    @ViewBuilder
    private var identity: some View {
        if self.hasVisibleAccountProjection, let snapshot = self.account.account {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                // Server names and email are data, never localization keys or identity selectors.
                Text(verbatim: snapshot.account.displayName)
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let email = snapshot.account.email, !email.isEmpty {
                    Text(verbatim: email)
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if !self.profiles.isPrivateDataVisible, !self.profiles.isTransitioning,
                  self.account.state != .signingIn {
            Text(AppLocalization.text("account.profile.unavailable", defaultValue: "Account data is temporarily hidden. Finish the current recording or operation, then retry sign-out."))
                .font(self.theme.typography.body)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        } else if self.account.state == .signingIn || !self.profiles.isPrivateDataVisible ||
                    self.account.state == .signedIn || self.account.state == .reauthenticationRequired {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                ProgressView().controlSize(.small)
                Text(self.account.state == .signingIn
                     ? AppLocalization.text("account.state.signingIn", defaultValue: "Signing in")
                     : AppLocalization.text("account.state.updating", defaultValue: "Updating account"))
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
        } else {
            Text(AppLocalization.text("account.guest.explanation", defaultValue: "Sign-in is optional. You can record and export without an account."))
                .font(self.theme.typography.body)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func workspacePicker(snapshot: AccountSnapshot, context: AccountContext, projectionRevision: UUID) -> some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Text(AppLocalization.text("account.workspace.title", defaultValue: "Workspace"))
                .font(self.theme.typography.bodySmallStrong)
                .foregroundStyle(self.theme.palette.primaryText)
            if snapshot.organizations.allSatisfy({ $0.workspaces.isEmpty }) {
                Text(AppLocalization.text("account.workspace.empty", defaultValue: "No workspaces are available for this account. You can continue recording on this device."))
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Menu {
                    ForEach(snapshot.organizations, id: \.id) { organization in
                        Section {
                            ForEach(organization.workspaces, id: \.id) { workspace in
                                Button {
                                    self.perform(.workspace(organizationID: organization.id, workspaceID: workspace.id, context: context),
                                                 generation: context.generation, projectionRevision: projectionRevision)
                                } label: {
                                    if context.organizationID == organization.id && context.workspaceID == workspace.id {
                                        Label { Text(verbatim: workspace.name) } icon: { Image(systemName: "checkmark") }
                                    } else {
                                        Text(verbatim: workspace.name)
                                    }
                                }
                            }
                        } header: {
                            Text(verbatim: organization.name)
                        }
                    }
                } label: {
                    if let organization = snapshot.organizations.first(where: { $0.id == context.organizationID }),
                       let workspace = organization.workspaces.first(where: { $0.id == context.workspaceID }) {
                        Text(verbatim: organization.name + " / " + workspace.name)
                    } else {
                        Text(AppLocalization.text("account.workspace.choose", defaultValue: "Choose a workspace"))
                    }
                }
                .fluidDropdownStyle()
                .disabled(self.isWorking || !self.account.isSignInAvailable)
                .id(projectionRevision)
                .accessibilityIdentifier("account.workspace")
            }
        }
    }

    @ViewBuilder
    private func actions(generation: UUID, projectionRevision: UUID) -> some View {
        if self.account.state == .signingIn {
            Button(AppLocalization.text("account.action.cancelSignIn", defaultValue: "Cancel sign-in")) {
                self.cancelSignIn(generation: generation)
            }
            .fluidAction()
            .disabled(self.isCancelling)
            .accessibilityIdentifier("account.cancel")
        } else if let configuration = self.account.legacyConfiguration,
                  self.account.state == .signedOut || self.account.state == .reauthenticationRequired {
            if self.profiles.isPrivateDataVisible, !self.profiles.isTransitioning {
                self.legacySignIn(configuration: configuration, generation: generation, projectionRevision: projectionRevision)
                    .disabled(self.isWorking || !self.account.isSignInAvailable)
            }
            if self.account.state == .reauthenticationRequired || (self.account.presentationError != nil && !self.account.isSignInAvailable) {
                Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out")) {
                    self.perform(.signOut, generation: generation, projectionRevision: projectionRevision)
                }
                .fluidAction()
                .disabled(self.isWorking)
                .accessibilityIdentifier("account.sign-out")
            }
        } else if self.account.state == .signedIn || self.account.state == .reauthenticationRequired {
            ViewThatFits(in: .horizontal) {
                HStack { self.signedInActions(generation: generation, projectionRevision: projectionRevision) }
                VStack(alignment: .leading) { self.signedInActions(generation: generation, projectionRevision: projectionRevision) }
            }
        } else if self.account.configuration != nil {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                Button(AppLocalization.text("account.action.signIn", defaultValue: "Sign in")) {
                    self.perform(.signIn, generation: generation, projectionRevision: projectionRevision)
                }
                .fluidAction()
                .disabled(self.isWorking || !self.account.isSignInAvailable)
                .accessibilityIdentifier("account.sign-in")
                if !self.account.isSignInAvailable && !self.isWorking {
                    Text(AppLocalization.text("account.unavailable", defaultValue: "Sign-in is not available yet. You can continue using this device."))
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if self.account.presentationError != nil {
                        Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out")) {
                            self.perform(.signOut, generation: generation, projectionRevision: projectionRevision)
                        }
                        .fluidAction()
                        .accessibilityIdentifier("account.retry-sign-out")
                    }
                }
            }
        }
    }

    private func legacySignIn(configuration: LegacyAccountConfiguration, generation: UUID, projectionRevision: UUID) -> some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Text(verbatim: configuration.apiBaseURL.absoluteString)
                .font(self.theme.typography.captionStrong)
                .accessibilityIdentifier("account.legacy.destination")
            TextField(AppLocalization.text("account.legacy.email", defaultValue: "Email"), text: self.$fields.email)
                .textContentType(.username)
                .accessibilityIdentifier("account.legacy.email")
            SecureField(AppLocalization.text("account.legacy.password", defaultValue: "Password"), text: self.$fields.password)
                .textContentType(.password)
                .accessibilityIdentifier("account.legacy.password")
            Text(AppLocalization.text("account.legacy.sessionOnly"))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Button(AppLocalization.text(self.account.state == .reauthenticationRequired
                    ? "account.action.reauthenticate" : "account.action.signIn")) {
                guard let values = self.fields.take() else { return }
                self.perform(
                    .legacySignIn(email: values.email, password: values.password),
                    generation: generation,
                    projectionRevision: projectionRevision
                )
            }
            .fluidAction()
            .disabled(!self.fields.canSubmit)
            .accessibilityIdentifier("account.sign-in")
        }
    }

    @ViewBuilder
    private func signedInActions(generation: UUID, projectionRevision: UUID) -> some View {
        if self.account.state == .reauthenticationRequired {
            Button(AppLocalization.text("account.action.reauthenticate", defaultValue: "Sign in again")) {
                self.perform(.signIn, generation: generation, projectionRevision: projectionRevision)
            }
            .fluidAction()
            .disabled(self.isWorking || !self.account.isSignInAvailable)
        }
        Button(AppLocalization.text("account.action.switchPerson", defaultValue: "Switch account")) {
            self.perform(.switchPerson, generation: generation, projectionRevision: projectionRevision)
        }
        .fluidAction()
        .disabled(self.isWorking || !self.account.isSignInAvailable)
        .accessibilityIdentifier("account.switch")
        Button(AppLocalization.text("account.action.signOut", defaultValue: "Sign out")) {
            self.perform(.signOut, generation: generation, projectionRevision: projectionRevision)
        }
        .fluidAction()
        .disabled(self.isWorking)
        .accessibilityIdentifier("account.sign-out")
    }

    private var visibleError: AccountError? {
        if self.actionErrorGeneration == self.account.generation, let actionError { return actionError }
        return self.account.presentationError
    }

    private func perform(_ action: Action, generation: UUID, projectionRevision: UUID) {
        guard !self.isWorking, self.account.generation == generation else { return }
        let id = UUID()
        self.operationID = id
        self.onActivityChanged(true)
        self.actionError = nil
        self.actionErrorGeneration = nil
        Task { @MainActor in
            defer {
                if self.operationID == id { self.operationID = nil }
                self.onActivityChanged(self.isWorking)
            }
            guard self.account.generation == generation else { return }
            do {
                switch action {
                case .signOut:
                    // Cleanup remains available while private projections are concealed.
                    await self.signOut()
                case .signIn:
                    guard self.profiles.projectionRevision == projectionRevision, self.profiles.isPrivateDataVisible else { return }
                    try self.profiles.requireTransitionAdmission()
                    await self.account.signIn()
                case let .legacySignIn(email, password):
                    guard self.profiles.projectionRevision == projectionRevision, self.profiles.isPrivateDataVisible,
                          self.account.isLegacySession, self.account.isSignInAvailable,
                          self.account.state == .signedOut || self.account.state == .reauthenticationRequired else { return }
                    try self.profiles.requireTransitionAdmission()
                    await self.account.signIn(email: email, password: password)
                case .switchPerson:
                    guard self.profiles.projectionRevision == projectionRevision, self.profiles.isPrivateDataVisible else { return }
                    try self.profiles.requireTransitionAdmission()
                    await self.account.switchPerson()
                case let .workspace(organizationID, workspaceID, context):
                    guard self.account.isCurrent(context), self.profiles.projectionRevision == projectionRevision,
                          self.profiles.isPrivateDataVisible else { return }
                    try self.profiles.requireTransitionAdmission()
                    try await self.account.selectWorkspace(organizationID: organizationID, workspaceID: workspaceID)
                }
            } catch {
                // Local admission errors belong only to the original visible projection.
                // A failed account transition publishes its own authoritative error through N1.
                if self.operationID == id, self.account.generation == generation,
                   self.profiles.projectionRevision == projectionRevision, self.profiles.isPrivateDataVisible {
                    self.actionError = (error as? AccountError) ?? .invalidResponse
                    self.actionErrorGeneration = generation
                }
            }
        }
    }

    private func cancelSignIn(generation: UUID) {
        guard !self.isCancelling, self.account.state == .signingIn, self.account.generation == generation else { return }
        self.isCancelling = true
        self.onActivityChanged(true)
        Task { @MainActor in
            defer {
                self.isCancelling = false
                self.onActivityChanged(self.isWorking)
            }
            guard self.account.state == .signingIn, self.account.generation == generation else { return }
            await self.account.cancelSignIn()
        }
    }
}
