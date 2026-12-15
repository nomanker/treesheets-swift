import XCTest
@testable import TreeSheetsCore

final class ModelSmokeTests: XCTestCase {
    func testEmptySheetAndColorEncoding() {
        let sheet = Sheet.makeEmpty(cols: 4, rows: 3)
        XCTAssertEqual(sheet.root.grid?.cols, 4)
        XCTAssertEqual(sheet.root.grid?.rows, 3)
        XCTAssertEqual(TreeSheetsColor.cssHex(0xccdce2), "#e2dccc")
        XCTAssertEqual(TreeSheetsColor.fromCSSHex("#e2dccc"), 0xccdce2)
    }
}
