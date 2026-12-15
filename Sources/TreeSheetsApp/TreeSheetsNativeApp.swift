import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

@main
struct TreeSheetsNativeApp: App {
    var body: some Scene {
        WindowGroup("TreeSheets") {
            Text("TreeSheets Native Swift + Metal")
                .frame(minWidth: 640, minHeight: 480)
        }
    }
}
