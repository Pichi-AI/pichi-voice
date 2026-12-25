@testable import PichiVoiceMobile
import XCTest

@MainActor
final class MobileAboutTests: XCTestCase {
    func testDetailsNameTheBuildAndTheDevice() {
        let details = MobileAppDetails(name: "Pichi Voice", version: "1.0", build: "48", systemName: "iPadOS",
                                       systemVersion: "17.7.11", device: "iPad7,1")
        XCTAssertEqual(details.version, "1.0 (48)")
        XCTAssertEqual(details.text, "Pichi Voice 1.0 (48), iPadOS 17.7.11, iPad7,1")
    }

    func testAMissingNumberLeavesNoEmptyParentheses() {
        func version(_ version: String?, _ build: String?) -> String {
            MobileAppDetails(name: "", version: version, build: build, systemName: "", systemVersion: "", device: "").version
        }
        XCTAssertEqual(version("1.0", nil), "1.0")
        XCTAssertEqual(version(nil, "48"), "(48)")
        XCTAssertEqual(version(nil, nil), "")
    }

    func testTheRunningAppNamesItself() throws {
        let details = MobileAppDetails.current, info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(details.name, AppBrand.appName)
        XCTAssertEqual(details.version, "\(try XCTUnwrap(info["CFBundleShortVersionString"])) (\(try XCTUnwrap(info["CFBundleVersion"])))")
        XCTAssertNotNil(details.device.range(of: "^i(Phone|Pad)[0-9]+,[0-9]+$", options: .regularExpression), details.device)
    }

    func testEveryRowIsTranslated() {
        for key in ["about.title", "about.version", "about.system", "about.device", "about.copy"] {
            XCTAssertNotEqual(AppLocalization.text(key), key)
        }
    }
}
