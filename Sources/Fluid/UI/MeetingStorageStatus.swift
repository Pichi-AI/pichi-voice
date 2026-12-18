import AppKit
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI

/// Capacity is captured once for readiness; its presentation follows the interface locale.
nonisolated enum MeetingStorageStatus: Equatable, Sendable {
    case checking, unavailable
    case available(bytes: Int64)

    func text(language: PichiInterfaceLanguage = AppLocalization.language, bundle: Bundle = .main) -> String {
        switch self {
        case .checking: return AppLocalization.text("Checking…", language: language, bundle: bundle)
        case .unavailable: return AppLocalization.text("Storage availability unavailable", language: language, bundle: bundle)
        case let .available(bytes):
            let size = bytes.formatted(.byteCount(style: .file).locale(language.locale))
            return AppLocalization.format("%@ available", language: language, bundle: bundle, arguments: [size])
        }
    }
}
