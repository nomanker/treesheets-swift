import Foundation
import Metal
import TreeSheetsCore

public enum TreeSheetsMetalBootstrap {
    public static func defaultDeviceName() -> String? {
        MTLCreateSystemDefaultDevice()?.name
    }
}
