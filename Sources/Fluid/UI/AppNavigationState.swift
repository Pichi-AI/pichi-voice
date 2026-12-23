//
//  AppNavigationState.swift
//  fluid
//
//  Navigation state shared by the main app and settings sidebars.
//

import Foundation

enum SidebarItem: Hashable {
    case welcome
    case voiceEngine
    case aiEnhancements
    case cleanupStyles
    case fileTranscription
    case meetingTranscription
    case customDictionary
    case stats
    case history
    case changelog
    case feedback
    case commandMode
    case rewriteMode

    static let prewarmedPages: [SidebarItem] = [
        .voiceEngine, .aiEnhancements, .cleanupStyles, .fileTranscription, .meetingTranscription,
        .customDictionary, .stats, .history, .changelog, .commandMode,
    ]

    var title: String {
        self.title(profile: AppBrand.profile, language: AppLocalization.language)
    }

    /// Resolve UI keys before branding. Consumers display this result verbatim.
    func title(profile: BrandProfile, language: PichiInterfaceLanguage, bundle: Bundle = .main) -> String {
        switch self {
        case .welcome: AppLocalization.text("Dashboard", language: language, bundle: bundle)
        case .voiceEngine: AppLocalization.text("Voice Engine", language: language, bundle: bundle)
        case .aiEnhancements: AppLocalization.text("AI Settings", language: language, bundle: bundle)
        case .cleanupStyles: AppLocalization.text("Cleanup Styles", language: language, bundle: bundle)
        case .fileTranscription: AppLocalization.text("File Transcription", language: language, bundle: bundle)
        case .meetingTranscription: AppBrand.text("FluidMeet", profile: profile, language: language, bundle: bundle)
        case .customDictionary: AppLocalization.text("Custom Dictionary", language: language, bundle: bundle)
        case .stats: AppLocalization.text("Stats", language: language, bundle: bundle)
        case .history: AppLocalization.text("History", language: language, bundle: bundle)
        case .changelog: AppLocalization.text("Change logs", language: language, bundle: bundle)
        case .feedback: AppLocalization.text("Feedback", language: language, bundle: bundle)
        case .commandMode: AppLocalization.text("Command Mode", language: language, bundle: bundle)
        case .rewriteMode: AppLocalization.text("Edit Mode", language: language, bundle: bundle)
        }
    }
}

/// Read-only projection; changing chrome cannot navigate or alter a page's state.
struct AppPagePresentation: Equatable {
    let title: String
    let showsPageActions: Bool

    init(destination: SidebarItem?, settings: SettingsNavigationState) {
        self.title = settings.selectedSection?.title ?? (destination ?? .welcome).title
        self.showsPageActions = !settings.isPresented
    }
}

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case fluidMeet
    case dictation
    case dictationFormatting
    case shortcuts
    case notifications
    case audio
    case overlay
    case agents
    case dataAndDiagnostics
    case experimental

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .fluidMeet: return AppBrand.text("FluidMeet Settings")
        case .general: return AppLocalization.text("General")
        case .dictation: return AppLocalization.text("Dictation")
        case .dictationFormatting: return AppLocalization.text("Dictation Formatting")
        case .shortcuts: return AppLocalization.text("Shortcuts")
        case .notifications: return AppLocalization.text("Notifications")
        case .audio: return AppLocalization.text("Audio")
        case .overlay: return AppLocalization.text("Overlay")
        case .agents: return AppLocalization.text("AI Agents")
        case .dataAndDiagnostics: return AppLocalization.text("Data & Diagnostics")
        case .experimental: return AppLocalization.text("Experimental")
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .fluidMeet: return "person.2"
        case .dictation: return "mic"
        case .dictationFormatting: return "textformat"
        case .shortcuts: return "keyboard"
        case .notifications: return "bell"
        case .audio: return "speaker.wave.2"
        case .overlay: return "rectangle.on.rectangle"
        case .agents: return "point.3.connected.trianglepath.dotted"
        case .dataAndDiagnostics: return "wrench.and.screwdriver"
        case .experimental: return "flask"
        }
    }
}

struct SettingsNavigationState: Equatable {
    var selectedSection: SettingsSection?
    private(set) var returnDestination: SidebarItem = .welcome

    var isPresented: Bool {
        self.selectedSection != nil
    }

    func isLeaving(_ section: SettingsSection, for destination: SettingsSection?) -> Bool {
        self.selectedSection == section && destination != section
    }

    mutating func present(_ section: SettingsSection, returningTo currentDestination: SidebarItem?) {
        if !self.isPresented {
            self.returnDestination = currentDestination ?? .welcome
        }
        self.selectedSection = section
    }

    mutating func dismiss() -> SidebarItem {
        self.selectedSection = nil
        return self.returnDestination
    }

    mutating func leaveForApp() {
        self.selectedSection = nil
    }
}
