import XCTest
@testable import NaisePlus

final class NaiseScreenLayoutTests: XCTestCase {
    func testPortraitHomeUsesAvailableViewportAndRetainsMetadataSpace() {
        let empty = NaiseScreenLayout.homeHeroHeight(availableHeight: 665, hasVideo: false, hasDiagnostic: false)
        let imported = NaiseScreenLayout.homeHeroHeight(availableHeight: 665, hasVideo: true, hasDiagnostic: false)
        let diagnosed = NaiseScreenLayout.homeHeroHeight(availableHeight: 665, hasVideo: true, hasDiagnostic: true)
        XCTAssertEqual(empty, 463)
        XCTAssertEqual(imported, 416)
        XCTAssertEqual(diagnosed, 372)
        XCTAssertEqual(NaiseScreenLayout.homeHeroHeight(availableHeight: 100, hasVideo: true, hasDiagnostic: true), 0)
    }

    func testEnhanceDistributesHeightWithoutShrinkingControls() {
        let idle = NaiseScreenLayout.enhanceRowExtra(availableHeight: 665, wide: false, processing: false)
        let active = NaiseScreenLayout.enhanceRowExtra(availableHeight: 665, wide: false, processing: true)
        XCTAssertEqual(idle, 54.0 / 7.0, accuracy: 0.0001)
        XCTAssertEqual(active, 4, accuracy: 0.0001)
        XCTAssertEqual(NaiseScreenLayout.enhanceRowExtra(availableHeight: 400, wide: false, processing: true), 0)
        XCTAssertEqual(NaiseScreenLayout.enhanceRowExtra(availableHeight: 900, wide: false, processing: false), 10)
        XCTAssertEqual(NaiseScreenLayout.enhanceRowExtra(availableHeight: 665, wide: true, processing: false), 0)
    }

    func testQualityControlsKeepEqualWidthOnBothRows() {
        XCTAssertEqual(NaiseScreenLayout.qualityControlWidth(availableWidth: 361, wide: false), 182)
        XCTAssertEqual(NaiseScreenLayout.qualityControlWidth(availableWidth: 288, wide: false), 148)
        XCTAssertEqual(NaiseScreenLayout.qualityControlWidth(availableWidth: 700, wide: true), 182)
    }
}
