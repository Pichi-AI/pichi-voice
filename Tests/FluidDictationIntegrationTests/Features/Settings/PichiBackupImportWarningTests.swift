import AppKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the backup import warning reads in the interface language, including the file transcript notes.
@MainActor
final class PichiBackupImportWarningTests: XCTestCase {
    func testRussianImportWarningMatchesTheFileTranscriptPayload() {
        let originalLanguage = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let originalLanguage { setenv("PICHI_INTERFACE_LANGUAGE", originalLanguage, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.russian.rawValue, 1)

        let date = Date(timeIntervalSince1970: 1_800_000_100)
        let formatter = DateFormatter()
        formatter.locale = PichiInterfaceLanguage.russian.locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        func expected(_ changes: String) -> String {
            "\(changes)\n\nДата экспорта: \(formatter.string(from: date))\nКлючи API не входят в резервную копию и не будут изменены."
        }
        func alert(_ count: Int?) -> NSAlert {
            SettingsView.backupImportConfirmation(exportedAt: date, fileTranscriptCount: count)
        }
        let replaced = "Текущие настройки, профили промптов, словарь, история диктовок и статистика будут заменены."
        let cleared = "В этой резервной копии нет расшифровок файлов. При импорте сохранённые расшифровки файлов будут удалены."
        let restored = "Расшифровки файлов из этой резервной копии заменят сохранённые расшифровки файлов."

        // An older backup without the field says nothing about file transcripts.
        XCTAssertEqual(alert(nil).informativeText, expected(replaced))
        XCTAssertEqual(alert(0).informativeText, expected(replaced + " " + cleared))
        XCTAssertEqual(alert(1).informativeText, expected(replaced + " " + restored))
        XCTAssertEqual(alert(12).informativeText, expected(replaced + " " + restored))

        let confirmation = alert(1)
        XCTAssertEqual(confirmation.messageText, "Импортировать эту резервную копию?")
        XCTAssertEqual(confirmation.buttons.map(\.title), ["Импортировать", "Отмена"])
    }
}
