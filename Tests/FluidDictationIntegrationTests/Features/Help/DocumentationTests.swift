import AppKit
import SwiftUI
import XCTest
@testable import FluidVoice_Debug

@MainActor
final class DocumentationTests: XCTestCase {
    func testDocumentationFallsBackFromRegionalToBaseThenDefaultThenBrandWebsite() {
        var package = BrandPackage(profile: .neutral, links: BrandLinks(documentation: [
            "default": "https://example.org/guide", "fr": "https://example.org/fr/guide",
            "fr-CA": "https://example.org/ca/guide",
        ]))
        XCTAssertEqual(package.documentationURL(for: Locale(identifier: "fr-CA"))?.path, "/ca/guide")
        XCTAssertEqual(package.documentationURL(for: Locale(identifier: "fr-FR"))?.path, "/fr/guide")
        XCTAssertEqual(package.documentationURL(for: Locale(identifier: "ru"))?.path, "/guide")
        package.links = nil
        XCTAssertEqual(package.documentationURL(for: Locale(identifier: "en"))?.absoluteString, package.profile.website)
    }

    func testImportedDocumentationURLsUseTheSameHTTPSValidationAsPublicBrandLinks() {
        for url in ["http://example.org/docs", "https://user@example.org/docs"] {
            let package = BrandPackage(profile: .neutral, links: BrandLinks(documentation: ["en": url]))
            XCTAssertThrowsError(try package.validate())
        }
    }

    func testPressingDocumentationButtonsOpensTheirLocalizedPages() async throws {
        for (language, prefix) in [("en", ""), ("ru", "/ru")] {
            for topic: DocumentationTopic? in [nil, .meetingAudio, .dictation] {
                var opened: [URL] = []
                let view = DocumentationButton(topic: topic)
                    .environment(\.locale, Locale(identifier: language))
                    .environment(\.openURL, OpenURLAction { url in
                        opened.append(url)
                        return .handled
                    })
                    .fixedSize()
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                let point = NSPoint(x: host.frame.width / 2, y: host.frame.height / 2)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                    ))
                    window.sendEvent(event)
                    await Task.yield()
                }
                let root = "https://pichi.ai" + prefix + "/voice/docs/"
                XCTAssertEqual(opened.map(\.absoluteString), [root + (topic.map { $0.rawValue + "/" } ?? "")])
            }
        }
    }

    func testLegacyContextLinksOpenTheOriginalBrandWebsite() {
        let legacy = BrandPackage(profile: .neutral)
        XCTAssertEqual(legacy.documentationURL(for: Locale(identifier: "ru"), topic: .dictation)?.absoluteString,
                       legacy.profile.website)
    }
}
