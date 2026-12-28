//
//  AppNavigationState.swift
//  fluid
//
//  Navigation state shared by the main app and settings sidebars.
//

import CoreGraphics
import Foundation

enum SidebarItem: Hashable, CaseIterable {
    case welcome
    case models
    case fileTranscription
    case meetingTranscription
    case customDictionary
    case stats
    case history
    case changelog
    case feedback
    case commandMode
    case rewriteMode

    // The recording and file libraries observe speech activity. Building them speculatively
    // makes every dictation lay out both lists even before their first visit.
    // AppPageHost still caches each library as soon as the user opens it.
    static let prewarmedPages: [SidebarItem] = [
        .customDictionary, .stats, .history, .changelog, .commandMode,
    ]

    /// Pages that already show today's words and time saved, so the toolbar doesn't repeat them.
    var showsTodaySummary: Bool {
        self == .welcome || self == .stats
    }

    var title: String {
        self.title(profile: AppBrand.profile, language: AppLocalization.language)
    }

    /// Resolve UI keys before branding. Consumers display this result verbatim.
    func title(profile: BrandProfile, language: PichiInterfaceLanguage, bundle: Bundle = .main) -> String {
        switch self {
        case .welcome: AppLocalization.text("Dashboard", language: language, bundle: bundle)
        case .models: AppLocalization.text("Speech & AI", language: language, bundle: bundle)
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

enum ModelsSection: Equatable {
    case speechPicker
    case speechPreview(SettingsStore.SpeechModel)
    case cleanupPicker
    case cleanupPreview(String)
    case cleanupManagement
    case overview
    case cloudProviders
    case cleanupStyles
    case editMode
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
        case .fluidMeet: return AppBrand.text("FluidMeet")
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

/// Settings' own column inside the shared pop-up size (`FluidPopupLayout`).
enum SettingsPopupLayout {
    static let sidebarWidth: CGFloat = 220
}
