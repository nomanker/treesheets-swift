import XCTest
@testable import TreeSheetsMetal

final class MetalSmokeTests: XCTestCase {
    func testMetalDeviceAvailable() {
        XCTAssertNotNil(TreeSheetsMetalBootstrap.defaultDeviceName())
    }
}
