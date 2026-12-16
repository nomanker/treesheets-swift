import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

// MARK: - 1:1 `treesheet/src/style.css` Light & Dark Theme Tokens

enum WorkbenchPalette {
    private static func dynamicColor(lightHex: UInt32, lightAlpha: CGFloat = 1.0, darkHex: UInt32, darkAlpha: CGFloat = 1.0) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? darkHex : lightHex
            let alpha = isDark ? darkAlpha : lightAlpha
            let r = CGFloat((hex >> 16) & 0xff) / 255.0
            let g = CGFloat((hex >> 8) & 0xff) / 255.0
            let b = CGFloat(hex & 0xff) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        }
    }

    static let chromeNS = dynamicColor(lightHex: 0xf6f6f8, darkHex: 0x292a2c)
    static let subtleNS = dynamicColor(lightHex: 0xededf0, darkHex: 0x222326)
    static let surfaceNS = dynamicColor(lightHex: 0xffffff, darkHex: 0x343538)
    static let textNS = dynamicColor(lightHex: 0x202124, darkHex: 0xf5f5f7)
    static let secondaryNS = dynamicColor(lightHex: 0x595b65, darkHex: 0xb9bbc3)
    static let lineNS = dynamicColor(lightHex: 0xd4d5da, darkHex: 0x494b50)
    static let hoverNS = dynamicColor(lightHex: 0xe4e5e9, darkHex: 0x44464b)
    static let accentNS = dynamicColor(lightHex: 0x1767b1, darkHex: 0x83bdff)
    static let tintNS = dynamicColor(lightHex: 0xe0edfa, darkHex: 0x263f5b)

    /// `--chrome` (`#f6f6f8` light / `#292a2c` dark)
    static var chrome: Color { Color(nsColor: chromeNS) }
    /// `--subtle` (`#ededf0` light / `#222326` dark)
    static var subtle: Color { Color(nsColor: subtleNS) }
    /// `--surface` (`#ffffff` light / `#343538` dark)
    static var surface: Color { Color(nsColor: surfaceNS) }
    /// `--text` (`#202124` light / `#f5f5f7` dark)
    static var text: Color { Color(nsColor: textNS) }
    /// `--secondary` (`#595b65` light / `#b9bbc3` dark)
    static var secondary: Color { Color(nsColor: secondaryNS) }
    /// `--line` (`#d4d5da` light / `#494b50` dark)
    static var line: Color { Color(nsColor: lineNS) }
    /// `--hover` (`#e4e5e9` light / `#44464b` dark)
    static var hover: Color { Color(nsColor: hoverNS) }
    /// `--accent` (`#1767b1` light / `#83bdff` dark)
    static var accent: Color { Color(nsColor: accentNS) }
    /// `--tint` (`#e0edfa` light / `#263f5b` dark)
    static var tint: Color { Color(nsColor: tintNS) }

    /// `#8889` / `#8887` swatch & palette chip border (`style.css` lines 133, 141)
    static let swatchBorder = Color(.sRGB, red: Double(0x88) / 255.0, green: Double(0x88) / 255.0, blue: Double(0x88) / 255.0, opacity: 0.55)
    static let pickerCellBorder = Color(.sRGB, red: Double(0x88) / 255.0, green: Double(0x88) / 255.0, blue: Double(0x88) / 255.0, opacity: 0.47)

    /// `#247ac3` split-drop preview border & tab insertion indicator (`style.css` lines 311–354)
    static let dropBorder = Color(.sRGB, red: Double(0x24) / 255.0, green: Double(0x7a) / 255.0, blue: Double(0xc3) / 255.0, opacity: 1.0)
    static let dropFill = Color(.sRGB, red: Double(0x24) / 255.0, green: Double(0x7a) / 255.0, blue: Double(0xc3) / 255.0, opacity: 0.11)
    static let primaryActionBlue = Color(.sRGB, red: Double(0x21) / 255.0, green: Double(0x66) / 255.0, blue: Double(0xa9) / 255.0, opacity: 1.0)
    static let dialogPrimaryBlue = Color(.sRGB, red: Double(0x1a) / 255.0, green: Double(0x70) / 255.0, blue: Double(0xdd) / 255.0, opacity: 1.0)
    static let dialogPrimaryBorder = Color(.sRGB, red: Double(0x0d) / 255.0, green: Double(0x60) / 255.0, blue: Double(0xc4) / 255.0, opacity: 1.0)
}

// MARK: - 1:1 Vector Tool Icons (`Toolbar.tsx` 24×24 Outlines & `images/material/toolbar/*.svg` 16×16 Masks)

enum WorkbenchIconKind: Hashable {
    case outline
    case folder
    case save
    case undo
    case redo
    case zoomout
    case zoomin
    case grid
    case photo
    case find
    case format
    case more
    case next
    case prev
    case close
    case bold
    case italic
    case underline
    case strikethrough
    case typewriter
    case link
    case note
    case alignauto
    case alignleft
    case aligncenter
    case alignright
    case valignauto
    case aligntop
    case alignmiddle
    case alignbottom
}

struct ToolIconView: View {
    let icon: WorkbenchIconKind
    var size: CGFloat = 18

    var body: some View {
        Canvas { ctx, canvasSize in
            let span = min(canvasSize.width, canvasSize.height)
            let scale24 = span / 24.0
            let scale16 = span / 16.0
            let stroke24 = StrokeStyle(lineWidth: 1.65 * scale24, lineCap: .round, lineJoin: .round)
            let shading = GraphicsContext.Shading.foreground

            func pt24(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale24, y: y * scale24)
            }

            func rect24(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: x * scale24, y: y * scale24, width: w * scale24, height: h * scale24)
            }

            func pt16(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale16, y: y * scale16)
            }

            func rect16(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: x * scale16, y: y * scale16, width: w * scale16, height: h * scale16)
            }

            switch icon {
            // MARK: 24×24 `Toolbar.tsx` Outline SVG Icons (`strokeWidth="1.65"`)
            case .outline:
                var p = Path()
                p.addRoundedRect(in: rect24(3, 3, 18, 18), cornerSize: CGSize(width: 3.5 * scale24, height: 3.5 * scale24))
                p.move(to: pt24(10, 3))
                p.addLine(to: pt24(10, 21))
                p.move(to: pt24(10, 11))
                p.addLine(to: pt24(21, 11))
                p.move(to: pt24(15, 11))
                p.addLine(to: pt24(15, 21))
                ctx.stroke(p, with: shading, style: stroke24)

            case .folder:
                // Exact `Toolbar.tsx` line 8:
                // M3 7V5.5A1.5 1.5 0 0 1 4.5 4H9l2 2h8.5A1.5 1.5 0 0 1 21 7.5V9
                // M3 8.5h17.4a1 1 0 0 1 1 1.2l-2 9a1.6 1.6 0 0 1-1.5 1.3H5a1.6 1.6 0 0 1-1.6-1.5L2.4 9.6A1 1 0 0 1 3.4 8.5Z
                var p = Path()
                p.move(to: pt24(3, 7))
                p.addLine(to: pt24(3, 5.5))
                p.addArc(center: pt24(4.5, 5.5), radius: 1.5 * scale24, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
                p.addLine(to: pt24(9, 4))
                p.addLine(to: pt24(11, 6))
                p.addLine(to: pt24(19.5, 6))
                p.addArc(center: pt24(19.5, 7.5), radius: 1.5 * scale24, startAngle: .degrees(270), endAngle: .degrees(360), clockwise: false)
                p.addLine(to: pt24(21, 9))

                p.move(to: pt24(3.4, 8.5))
                p.addLine(to: pt24(20.4, 8.5))
                p.addQuadCurve(to: pt24(21.4, 9.7), control: pt24(21.45, 8.5))
                p.addLine(to: pt24(19.4, 18.7))
                p.addQuadCurve(to: pt24(17.9, 20.0), control: pt24(19.1, 20.0))
                p.addLine(to: pt24(5.0, 20.0))
                p.addQuadCurve(to: pt24(3.4, 18.5), control: pt24(3.6, 20.0))
                p.addLine(to: pt24(2.4, 9.6))
                p.addQuadCurve(to: pt24(3.4, 8.5), control: pt24(2.35, 8.5))
                p.closeSubpath()
                ctx.stroke(p, with: shading, style: stroke24)

            case .save:
                var p = Path()
                p.move(to: pt24(12, 3))
                p.addLine(to: pt24(12, 14))
                p.move(to: pt24(8, 10))
                p.addLine(to: pt24(12, 14))
                p.addLine(to: pt24(16, 10))
                p.move(to: pt24(4, 15))
                p.addLine(to: pt24(4, 18.5))
                p.addArc(center: pt24(5.5, 18.5), radius: 1.5 * scale24, startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true)
                p.addLine(to: pt24(18.5, 20))
                p.addArc(center: pt24(18.5, 18.5), radius: 1.5 * scale24, startAngle: .degrees(90), endAngle: .degrees(0), clockwise: true)
                p.addLine(to: pt24(20, 15))
                ctx.stroke(p, with: shading, style: stroke24)

            case .undo:
                var p = Path()
                p.move(to: pt24(8, 5))
                p.addLine(to: pt24(3, 10))
                p.addLine(to: pt24(8, 15))
                p.move(to: pt24(3.5, 10))
                p.addLine(to: pt24(15, 10))
                p.addArc(center: pt24(15, 15.5), radius: 5.5 * scale24, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                ctx.stroke(p, with: shading, style: stroke24)

            case .redo:
                var p = Path()
                p.move(to: pt24(16, 5))
                p.addLine(to: pt24(21, 10))
                p.addLine(to: pt24(16, 15))
                p.move(to: pt24(20.5, 10))
                p.addLine(to: pt24(9, 10))
                p.addArc(center: pt24(9, 15.5), radius: 5.5 * scale24, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: true)
                ctx.stroke(p, with: shading, style: stroke24)

            case .zoomout:
                var p = Path()
                p.addEllipse(in: rect24(3.5, 3.5, 14, 14))
                p.move(to: pt24(16, 16))
                p.addLine(to: pt24(21, 21))
                p.move(to: pt24(7.5, 10.5))
                p.addLine(to: pt24(13.5, 10.5))
                ctx.stroke(p, with: shading, style: stroke24)

            case .zoomin:
                var p = Path()
                p.addEllipse(in: rect24(3.5, 3.5, 14, 14))
                p.move(to: pt24(16, 16))
                p.addLine(to: pt24(21, 21))
                p.move(to: pt24(7.5, 10.5))
                p.addLine(to: pt24(13.5, 10.5))
                p.move(to: pt24(10.5, 7.5))
                p.addLine(to: pt24(10.5, 13.5))
                ctx.stroke(p, with: shading, style: stroke24)

            case .grid:
                var p = Path()
                p.addRoundedRect(in: rect24(3, 4, 18, 16), cornerSize: CGSize(width: 2.5 * scale24, height: 2.5 * scale24))
                p.move(to: pt24(3, 10))
                p.addLine(to: pt24(21, 10))
                p.move(to: pt24(10, 10))
                p.addLine(to: pt24(10, 20))
                ctx.stroke(p, with: shading, style: stroke24)

            case .photo:
                var p = Path()
                p.addRoundedRect(in: rect24(3, 4, 18, 16), cornerSize: CGSize(width: 2.5 * scale24, height: 2.5 * scale24))
                p.addEllipse(in: rect24(6.8, 7.8, 2.4, 2.4))
                p.move(to: pt24(4, 18))
                p.addLine(to: pt24(9, 13))
                p.addLine(to: pt24(12, 16))
                p.addLine(to: pt24(16, 10))
                p.addLine(to: pt24(21, 16))
                ctx.stroke(p, with: shading, style: stroke24)

            case .find:
                var p = Path()
                p.addEllipse(in: rect24(3.4, 3.4, 14.2, 14.2))
                p.move(to: pt24(16, 16))
                p.addLine(to: pt24(21, 21))
                ctx.stroke(p, with: shading, style: stroke24)

            case .format:
                var p = Path()
                p.addRoundedRect(in: rect24(3, 4, 18, 16), cornerSize: CGSize(width: 3 * scale24, height: 3 * scale24))
                p.move(to: pt24(14, 4))
                p.addLine(to: pt24(14, 20))
                p.move(to: pt24(16.5, 9))
                p.addLine(to: pt24(18.5, 9))
                p.move(to: pt24(16.5, 12))
                p.addLine(to: pt24(18.5, 12))
                ctx.stroke(p, with: shading, style: stroke24)

            case .more:
                for cx in [5.0, 12.0, 19.0] {
                    let dot = Path(ellipseIn: rect24(cx - 1.6, 10.4, 3.2, 3.2))
                    ctx.fill(dot, with: shading)
                }

            case .next:
                var p = Path()
                p.move(to: pt24(9, 5))
                p.addLine(to: pt24(16, 12))
                p.addLine(to: pt24(9, 19))
                ctx.stroke(p, with: shading, style: stroke24)

            case .prev:
                var p = Path()
                p.move(to: pt24(15, 5))
                p.addLine(to: pt24(8, 12))
                p.addLine(to: pt24(15, 19))
                ctx.stroke(p, with: shading, style: stroke24)

            case .close:
                var p = Path()
                p.move(to: pt24(6, 6))
                p.addLine(to: pt24(18, 18))
                p.move(to: pt24(18, 6))
                p.addLine(to: pt24(6, 18))
                ctx.stroke(p, with: shading, style: stroke24)

            // MARK: 16×16 `images/material/toolbar/*.svg` Exact Vector Icons
            case .bold:
                // M3.5 2H8.5A2.5 2.5 0 0 1 8.5 7A3.5 3.5 0 0 1 9 14H3.5Z
                // M5.5 3.7V5.5H8.3A0.9 0.9 0 0 0 8.3 3.7Z
                // M5.5 8.7V12.3H8.7A1.8 1.8 0 0 0 8.7 8.7Z
                var p = Path()
                p.move(to: pt16(3.5, 2))
                p.addLine(to: pt16(8.5, 2))
                p.addArc(center: pt16(8.5, 4.5), radius: 2.5 * scale16, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                p.addArc(center: pt16(8.75, 10.5), radius: 3.5089 * scale16, startAngle: .degrees(-94.08), endAngle: .degrees(85.92), clockwise: false)
                p.addLine(to: pt16(3.5, 14))
                p.closeSubpath()

                p.move(to: pt16(5.5, 3.7))
                p.addLine(to: pt16(8.3, 3.7))
                p.addArc(center: pt16(8.3, 4.6), radius: 0.9 * scale16, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                p.addLine(to: pt16(5.5, 5.5))
                p.closeSubpath()

                p.move(to: pt16(5.5, 8.7))
                p.addLine(to: pt16(8.7, 8.7))
                p.addArc(center: pt16(8.7, 10.5), radius: 1.8 * scale16, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                p.addLine(to: pt16(5.5, 12.3))
                p.closeSubpath()
                ctx.fill(p, with: shading, style: FillStyle(eoFill: true))

            case .italic:
                // M7 2H12.5V3.4H10.8L8.6 12.6H10.4V14H5V12.6H6.8L9 3.4H7Z
                var p = Path()
                p.move(to: pt16(7, 2))
                p.addLine(to: pt16(12.5, 2))
                p.addLine(to: pt16(12.5, 3.4))
                p.addLine(to: pt16(10.8, 3.4))
                p.addLine(to: pt16(8.6, 12.6))
                p.addLine(to: pt16(10.4, 12.6))
                p.addLine(to: pt16(10.4, 14))
                p.addLine(to: pt16(5, 14))
                p.addLine(to: pt16(5, 12.6))
                p.addLine(to: pt16(6.8, 12.6))
                p.addLine(to: pt16(9, 3.4))
                p.addLine(to: pt16(7, 3.4))
                p.closeSubpath()
                ctx.fill(p, with: shading)

            case .underline:
                // M4 2H5.8V7.5A2.2 2.2 0 0 0 10.2 7.5V2H12V7.5A4 4 0 0 1 4 7.5Z M3 12.8H13V14.3H3Z
                var p = Path()
                p.move(to: pt16(4, 2))
                p.addLine(to: pt16(5.8, 2))
                p.addLine(to: pt16(5.8, 7.5))
                p.addArc(center: pt16(8.0, 7.5), radius: 2.2 * scale16, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: true)
                p.addLine(to: pt16(10.2, 2))
                p.addLine(to: pt16(12, 2))
                p.addLine(to: pt16(12, 7.5))
                p.addArc(center: pt16(8.0, 7.5), radius: 4.0 * scale16, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                p.closeSubpath()
                p.addRect(rect16(3, 12.8, 10, 1.5))
                ctx.fill(p, with: shading)

            case .strikethrough:
                // M10.8 4.3C10.3 3.3 9.3 2.7 8 2.7C6.4 2.7 5.2 3.6 5.2 4.9C5.2 6.3 6.5 7 8 7.4C9.6 7.9 10.9 8.6 10.9 10.3C10.9 11.9 9.6 13.2 8 13.2C6.5 13.2 5.4 12.5 4.9 11.4
                var sCurve = Path()
                sCurve.move(to: pt16(10.8, 4.3))
                sCurve.addCurve(to: pt16(8.0, 2.7), control1: pt16(10.3, 3.3), control2: pt16(9.3, 2.7))
                sCurve.addCurve(to: pt16(5.2, 4.9), control1: pt16(6.4, 2.7), control2: pt16(5.2, 3.6))
                sCurve.addCurve(to: pt16(8.0, 7.4), control1: pt16(5.2, 6.3), control2: pt16(6.5, 7.0))
                sCurve.addCurve(to: pt16(10.9, 10.3), control1: pt16(9.6, 7.9), control2: pt16(10.9, 8.6))
                sCurve.addCurve(to: pt16(8.0, 13.2), control1: pt16(10.9, 11.9), control2: pt16(9.6, 13.2))
                sCurve.addCurve(to: pt16(4.9, 11.4), control1: pt16(6.5, 13.2), control2: pt16(5.4, 12.5))
                ctx.stroke(sCurve, with: shading, style: StrokeStyle(lineWidth: 1.7 * scale16, lineCap: .butt, lineJoin: .round))
                ctx.fill(Path(rect16(2, 7.2, 12, 1.5)), with: shading)

            case .typewriter:
                // M3 2H13V5.5H11.5V3.5H8.8V12.5H10.5V14H5.5V12.5H7.2V3.5H4.5V5.5H3Z
                var p = Path()
                p.move(to: pt16(3, 2))
                p.addLine(to: pt16(13, 2))
                p.addLine(to: pt16(13, 5.5))
                p.addLine(to: pt16(11.5, 5.5))
                p.addLine(to: pt16(11.5, 3.5))
                p.addLine(to: pt16(8.8, 3.5))
                p.addLine(to: pt16(8.8, 12.5))
                p.addLine(to: pt16(10.5, 12.5))
                p.addLine(to: pt16(10.5, 14))
                p.addLine(to: pt16(5.5, 14))
                p.addLine(to: pt16(5.5, 12.5))
                p.addLine(to: pt16(7.2, 12.5))
                p.addLine(to: pt16(7.2, 3.5))
                p.addLine(to: pt16(4.5, 3.5))
                p.addLine(to: pt16(4.5, 5.5))
                p.addLine(to: pt16(3, 5.5))
                p.closeSubpath()
                ctx.fill(p, with: shading)

            case .link:
                // M6.4 9.6L9.6 6.4 M7.2 4.6L8.5 3.3A2.97 2.97 0 0 1 12.7 7.5L11.4 8.8 M8.8 11.4L7.5 12.7A2.97 2.97 0 0 1 3.3 8.5L4.6 7.2
                var p = Path()
                p.move(to: pt16(6.4, 9.6))
                p.addLine(to: pt16(9.6, 6.4))

                let rLink: CGFloat = 2.969848 * scale16
                p.move(to: pt16(7.2, 4.6))
                p.addLine(to: pt16(8.5, 3.3))
                p.addArc(center: pt16(10.6, 5.4), radius: rLink, startAngle: .degrees(-135), endAngle: .degrees(45), clockwise: false)
                p.addLine(to: pt16(11.4, 8.8))

                p.move(to: pt16(8.8, 11.4))
                p.addLine(to: pt16(7.5, 12.7))
                p.addArc(center: pt16(5.4, 10.6), radius: rLink, startAngle: .degrees(45), endAngle: .degrees(225), clockwise: false)
                p.addLine(to: pt16(4.6, 7.2))
                ctx.stroke(p, with: shading, style: StrokeStyle(lineWidth: 1.6 * scale16, lineCap: .round, lineJoin: .round))

            case .note:
                // M2 2H14V10.5L10.5 14H2Z M3.5 3.5V12.5H9.5V9.5H12.5V3.5Z M5 5.5H11V7H5Z M5 8.5H8V10H5Z
                var p = Path()
                p.move(to: pt16(2, 2))
                p.addLine(to: pt16(14, 2))
                p.addLine(to: pt16(14, 10.5))
                p.addLine(to: pt16(10.5, 14))
                p.addLine(to: pt16(2, 14))
                p.closeSubpath()

                p.move(to: pt16(3.5, 3.5))
                p.addLine(to: pt16(3.5, 12.5))
                p.addLine(to: pt16(9.5, 12.5))
                p.addLine(to: pt16(9.5, 9.5))
                p.addLine(to: pt16(12.5, 9.5))
                p.addLine(to: pt16(12.5, 3.5))
                p.closeSubpath()

                p.addRect(rect16(5, 5.5, 6, 1.5))
                p.addRect(rect16(5, 8.5, 3, 1.5))
                ctx.fill(p, with: shading, style: FillStyle(eoFill: true))

            case .alignauto:
                // M2 4L5 1.5V6.5Z M14 4L11 1.5V6.5Z M5 3.25H11V4.75H5Z M2 8.5H14V10H2Z M2 11.5H6.5V13H2Z M9.5 11.5H14V13H9.5Z
                var p = Path()
                p.move(to: pt16(2, 4))
                p.addLine(to: pt16(5, 1.5))
                p.addLine(to: pt16(5, 6.5))
                p.closeSubpath()

                p.move(to: pt16(14, 4))
                p.addLine(to: pt16(11, 1.5))
                p.addLine(to: pt16(11, 6.5))
                p.closeSubpath()

                p.addRect(rect16(5, 3.25, 6, 1.5))
                p.addRect(rect16(2, 8.5, 12, 1.5))
                p.addRect(rect16(2, 11.5, 4.5, 1.5))
                p.addRect(rect16(9.5, 11.5, 4.5, 1.5))
                ctx.fill(p, with: shading)

            case .alignleft:
                var p = Path()
                p.addRect(rect16(2, 2.5, 12, 1.5))
                p.addRect(rect16(2, 5.5, 8, 1.5))
                p.addRect(rect16(2, 8.5, 12, 1.5))
                p.addRect(rect16(2, 11.5, 8, 1.5))
                ctx.fill(p, with: shading)

            case .aligncenter:
                var p = Path()
                p.addRect(rect16(2, 2.5, 12, 1.5))
                p.addRect(rect16(4, 5.5, 8, 1.5))
                p.addRect(rect16(2, 8.5, 12, 1.5))
                p.addRect(rect16(4, 11.5, 8, 1.5))
                ctx.fill(p, with: shading)

            case .alignright:
                var p = Path()
                p.addRect(rect16(2, 2.5, 12, 1.5))
                p.addRect(rect16(6, 5.5, 8, 1.5))
                p.addRect(rect16(2, 8.5, 12, 1.5))
                p.addRect(rect16(6, 11.5, 8, 1.5))
                ctx.fill(p, with: shading)

            case .valignauto:
                // M4 1.5L6.5 4.5H1.5Z M4 14.5L1.5 11.5H6.5Z M3.25 4.5H4.75V11.5H3.25Z M8.5 5.5H14V7H8.5Z M8.5 9H14V10.5H8.5Z
                var p = Path()
                p.move(to: pt16(4, 1.5))
                p.addLine(to: pt16(6.5, 4.5))
                p.addLine(to: pt16(1.5, 4.5))
                p.closeSubpath()

                p.move(to: pt16(4, 14.5))
                p.addLine(to: pt16(1.5, 11.5))
                p.addLine(to: pt16(6.5, 11.5))
                p.closeSubpath()

                p.addRect(rect16(3.25, 4.5, 1.5, 7))
                p.addRect(rect16(8.5, 5.5, 5.5, 1.5))
                p.addRect(rect16(8.5, 9, 5.5, 1.5))
                ctx.fill(p, with: shading)

            case .aligntop:
                var p = Path()
                p.addRect(rect16(1, 1, 14, 1))
                p.addRect(rect16(3, 4, 10, 1.5))
                p.addRect(rect16(3, 7, 7, 1.5))
                ctx.fill(p, with: shading)

            case .alignmiddle:
                var p = Path()
                p.addRect(rect16(1, 1, 14, 1))
                p.addRect(rect16(3, 5.75, 10, 1.5))
                p.addRect(rect16(3, 8.75, 7, 1.5))
                p.addRect(rect16(1, 14, 14, 1))
                ctx.fill(p, with: shading)

            case .alignbottom:
                var p = Path()
                p.addRect(rect16(3, 7.5, 10, 1.5))
                p.addRect(rect16(3, 10.5, 7, 1.5))
                p.addRect(rect16(1, 14, 14, 1))
                ctx.fill(p, with: shading)
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Reusable `.tool`, `.segments .tool`, and `.panel-button` Controls (`style.css` lines 74–129)

struct WorkbenchToolButton: View {
    let icon: WorkbenchIconKind
    var caption: String? = nil
    var captionFontSize: CGFloat? = nil
    var tooltip: String = ""
    var accessibilityLabelOverride: String? = nil
    var pressed: Bool = false
    var mixed: Bool = false
    var disabled: Bool = false
    var segmented: Bool = false
    var width: CGFloat = 30
    var height: CGFloat = 30
    var iconSize: CGFloat = 18
    let action: (_ recursive: Bool) -> Void

    @State private var isHovered: Bool = false

    private var resolvedAccessibilityLabel: String {
        if let explicit = accessibilityLabelOverride, !explicit.isEmpty {
            return explicit
        }
        if !tooltip.isEmpty {
            if let parenRange = tooltip.range(of: " (", options: .backwards),
               tooltip.hasSuffix(")") {
                let stripped = String(tooltip[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    return stripped
                }
            }
            return tooltip
        }
        return caption ?? ""
    }

    private var foregroundColor: Color {
        if pressed || mixed {
            return WorkbenchPalette.accent
        }
        return WorkbenchPalette.text
    }

    private var backgroundFill: Color {
        if segmented {
            if pressed {
                return WorkbenchPalette.surface
            }
            if mixed {
                return WorkbenchPalette.tint.opacity(0.6)
            }
            if isHovered && !disabled {
                return WorkbenchPalette.hover
            }
            return Color.clear
        } else {
            if pressed || mixed {
                return WorkbenchPalette.tint
            }
            if isHovered && !disabled {
                return WorkbenchPalette.hover
            }
            return Color.clear
        }
    }

    var body: some View {
        Button {
            let recursive = NSEvent.modifierFlags.contains(.shift)
            action(recursive)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                HStack(spacing: 5) {
                    ToolIconView(icon: icon, size: iconSize)
                    if let caption, !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: captionFontSize ?? (segmented ? 12 : 13), weight: .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, caption == nil ? 0 : 8)
                .fixedSize(horizontal: caption != nil, vertical: false)
                .frame(
                    minWidth: caption == nil ? width : nil,
                    maxWidth: segmented ? .infinity : nil,
                    minHeight: height,
                    maxHeight: height
                )
                .background(
                    RoundedRectangle(cornerRadius: segmented ? 4 : 6)
                        .fill(backgroundFill)
                        .shadow(color: (segmented && pressed) ? Color.black.opacity(0.12) : .clear, radius: 1.5, x: 0, y: 1)
                )

                if mixed {
                    Circle()
                        .fill(WorkbenchPalette.accent)
                        .frame(width: 4.5, height: 4.5)
                        .padding(3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .accessibilityLabel(resolvedAccessibilityLabel)
        .accessibilityAddTraits(pressed ? .isSelected : [])
        .modifier(OptionalAccessibilityValueModifier(value: mixed ? "mixed" : nil))
        .onHover { hovering in
            isHovered = hovering
        }
        .help(tooltip)
    }
}

private struct OptionalAccessibilityValueModifier: ViewModifier {
    let value: String?

    func body(content: Content) -> some View {
        if let value {
            content.accessibilityValue(value)
        } else {
            content
        }
    }
}

struct WorkbenchPanelButton: View {
    let title: String
    var expanded: Bool? = nil
    var primary: Bool = false
    var disabled: Bool = false
    var fullWidth: Bool = false
    var horizontalPadding: CGFloat = 9
    let action: () -> Void

    @State private var isHovered: Bool = false

    private var backgroundFill: Color {
        if primary {
            return WorkbenchPalette.primaryActionBlue
        }
        if expanded == true {
            return WorkbenchPalette.tint
        }
        if isHovered && !disabled {
            return WorkbenchPalette.hover
        }
        return WorkbenchPalette.surface
    }

    private var foregroundColor: Color {
        if primary {
            return .white
        }
        if expanded == true {
            return WorkbenchPalette.accent
        }
        return WorkbenchPalette.text
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: primary ? .medium : .regular))
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
                .padding(.horizontal, horizontalPadding)
                .frame(minHeight: 27)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(backgroundFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(primary ? Color.clear : WorkbenchPalette.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .accessibilityLabel(title)
        .accessibilityAddTraits(expanded == true ? .isSelected : [])
        .modifier(OptionalAccessibilityValueModifier(value: expanded.map { $0 ? "expanded" : "collapsed" }))
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Reliable First-Responder Canvas Focus Restoration Helper

@MainActor
enum WorkbenchFocusHelper {
    private static func collectCanvases(
        from view: NSView,
        metalCanvases: inout [MetalCanvasView],
        fallbackTextClients: inout [NSView]
    ) {
        if let mc = view as? MetalCanvasView {
            metalCanvases.append(mc)
        } else if view is NSTextInputClient, !(view is NSTextView) {
            fallbackTextClients.append(view)
        }
        for sub in view.subviews {
            collectCanvases(from: sub, metalCanvases: &metalCanvases, fallbackTextClients: &fallbackTextClients)
        }
    }

    static func allMetalCanvases(in explicitWindow: NSWindow? = nil) -> [MetalCanvasView] {
        guard let window = explicitWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
              let root = window.contentView else {
            return []
        }
        var metalCanvases: [MetalCanvasView] = []
        var fallbackTextClients: [NSView] = []
        collectCanvases(from: root, metalCanvases: &metalCanvases, fallbackTextClients: &fallbackTextClients)
        return metalCanvases
    }

    static func activeMetalCanvas(in explicitWindow: NSWindow? = nil, activeDocumentID: String? = nil) -> MetalCanvasView? {
        guard let window = explicitWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
              let root = window.contentView else {
            return nil
        }
        var metalCanvases: [MetalCanvasView] = []
        var fallbackTextClients: [NSView] = []
        collectCanvases(from: root, metalCanvases: &metalCanvases, fallbackTextClients: &fallbackTextClients)
        return metalCanvases.first(where: { $0.configuration.isFocusedPane && (activeDocumentID == nil || $0.document.id == activeDocumentID) })
            ?? metalCanvases.first(where: { activeDocumentID != nil && $0.document.id == activeDocumentID })
            ?? metalCanvases.first(where: { $0.configuration.isFocusedPane })
            ?? metalCanvases.first
    }

    @discardableResult
    static func focusCanvasSynchronously(in explicitWindow: NSWindow? = nil, activeDocumentID: String? = nil) -> Bool {
        guard let window = explicitWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
              let root = window.contentView else {
            return false
        }
        var metalCanvases: [MetalCanvasView] = []
        var fallbackTextClients: [NSView] = []
        collectCanvases(from: root, metalCanvases: &metalCanvases, fallbackTextClients: &fallbackTextClients)

        let target: NSView? =
            metalCanvases.first(where: { $0.configuration.isFocusedPane && (activeDocumentID == nil || $0.document.id == activeDocumentID) })
            ?? metalCanvases.first(where: { activeDocumentID != nil && $0.document.id == activeDocumentID })
            ?? metalCanvases.first(where: { $0.configuration.isFocusedPane })
            ?? metalCanvases.first
            ?? fallbackTextClients.first

        guard let target else { return false }
        if window.firstResponder !== target {
            return window.makeFirstResponder(target)
        }
        return true
    }

    static func restoreCanvasFocus(in explicitWindow: NSWindow? = nil, activeDocumentID: String? = nil) {
        _ = focusCanvasSynchronously(in: explicitWindow, activeDocumentID: activeDocumentID)
        DispatchQueue.main.async {
            _ = focusCanvasSynchronously(in: explicitWindow, activeDocumentID: activeDocumentID)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard let window = explicitWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView) else {
                return
            }
            _ = focusCanvasSynchronously(in: window, activeDocumentID: activeDocumentID)
        }
    }

    static func findTextField(withIdentifier identifier: String, in explicitWindow: NSWindow? = nil) -> PlainWorkbenchNSTextField? {
        guard let window = explicitWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
              let root = window.contentView else {
            return nil
        }
        func walk(_ view: NSView) -> PlainWorkbenchNSTextField? {
            if let tf = view as? PlainWorkbenchNSTextField, tf.identifier?.rawValue == identifier {
                return tf
            }
            for sub in view.subviews {
                if let match = walk(sub) {
                    return match
                }
            }
            return nil
        }
        return walk(root)
    }
}

// MARK: - Deterministic Single-Line AppKit `NSTextField` Bridge (`FindBar.tsx` & `FormatInspector.tsx` Parity)

@MainActor
final class PlainWorkbenchNSTextField: NSTextField {
    var onFocusChanged: ((Bool) -> Void)?
    var fixedSingleLineHeight: CGFloat = 16.0

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: fixedSingleLineHeight)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChanged?(true)
        }
        return accepted
    }
}

struct WorkbenchTextField: NSViewRepresentable {
    let fieldIdentifier: String
    @Binding var text: String
    var accessibilityLabelText: String
    var isDisabled: Bool = false
    var focusToken: Int = 0
    var shouldRequestFocus: Bool = false
    var applyCaretUTF16: Int? = nil
    var applyCaretToken: Int = 0
    var onFocusChange: ((Bool) -> Void)? = nil
    var onTextAndCaretChange: ((String, Int, Bool) -> Void)? = nil
    var onMoveUp: (() -> Bool)? = nil
    var onMoveDown: (() -> Bool)? = nil
    var onReturn: ((Bool) -> Void)? = nil
    var onEscape: (() -> Void)? = nil
    var onTab: ((Bool) -> Void)? = nil

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: WorkbenchTextField
        var isUpdatingProgrammatically: Bool = false
        var lastAppliedFocusToken: Int = -1
        var lastAppliedCaretToken: Int = 0
        var lastAppliedAccessibilityLabel: String = ""
        var singleLineHeight: CGFloat = 16.0

        init(parent: WorkbenchTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            guard !isUpdatingProgrammatically else { return }
            parent.onFocusChange?(true)
            if let tf = obj.object as? NSTextField,
               let editor = tf.currentEditor() as? NSTextView {
                parent.onTextAndCaretChange?(tf.stringValue, editor.selectedRange().location, editor.hasMarkedText())
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard !isUpdatingProgrammatically,
                  let tf = obj.object as? NSTextField else {
                return
            }
            let nextVal = tf.stringValue
            if parent.text != nextVal {
                parent.text = nextVal
            }
            if let editor = tf.currentEditor() as? NSTextView {
                parent.onTextAndCaretChange?(nextVal, editor.selectedRange().location, editor.hasMarkedText())
            } else {
                parent.onTextAndCaretChange?(nextVal, (nextVal as NSString).length, false)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !isUpdatingProgrammatically else { return }
            parent.onFocusChange?(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Match `!e.nativeEvent.isComposing` in `FindBar.tsx` & `FormatInspector.tsx`:
            // never intercept Return/Escape/Tab/Up/Down while macOS IME composition is active!
            if textView.hasMarkedText() {
                return false
            }

            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onTextAndCaretChange?(textView.string, textView.selectedRange().location, false)
                return parent.onMoveUp?() ?? false

            case #selector(NSResponder.moveDown(_:)):
                parent.onTextAndCaretChange?(textView.string, textView.selectedRange().location, false)
                return parent.onMoveDown?() ?? false

            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onTextAndCaretChange?(textView.string, textView.selectedRange().location, false)
                let isShift = (NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
                    || (commandSelector == #selector(NSResponder.insertLineBreak(_:)))
                parent.onReturn?(isShift)
                return true

            case #selector(NSResponder.cancelOperation(_:)),
                 #selector(NSTextView.complete(_:)):
                parent.onEscape?()
                return true

            case #selector(NSResponder.insertTab(_:)):
                parent.onTextAndCaretChange?(textView.string, textView.selectedRange().location, false)
                if let onTab = parent.onTab {
                    onTab(false)
                    return true
                }
                return false

            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTextAndCaretChange?(textView.string, textView.selectedRange().location, false)
                if let onTab = parent.onTab {
                    onTab(true)
                    return true
                }
                return false

            default:
                return false
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PlainWorkbenchNSTextField {
        let tf = PlainWorkbenchNSTextField(frame: .zero)
        tf.identifier = NSUserInterfaceItemIdentifier(fieldIdentifier)
        tf.delegate = context.coordinator
        tf.isBordered = false
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = .systemFont(ofSize: 13)
        tf.textColor = WorkbenchPalette.textNS
        tf.usesSingleLineMode = true
        tf.maximumNumberOfLines = 1
        tf.lineBreakMode = .byClipping
        tf.isContinuous = true
        tf.isAutomaticTextCompletionEnabled = false
        tf.cell?.wraps = false
        tf.cell?.isScrollable = true
        tf.stringValue = text
        tf.isEnabled = !isDisabled
        tf.setAccessibilityLabel(accessibilityLabelText)
        context.coordinator.lastAppliedAccessibilityLabel = accessibilityLabelText
        let measuredHeight = ceil(tf.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)).height ?? 16.0)
        let resolvedHeight = max(16.0, measuredHeight)
        tf.fixedSingleLineHeight = resolvedHeight
        context.coordinator.singleLineHeight = resolvedHeight
        tf.onFocusChanged = { [weak coordinator = context.coordinator] focused in
            guard let coordinator, !coordinator.isUpdatingProgrammatically else { return }
            coordinator.parent.onFocusChange?(focused)
        }
        return tf
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PlainWorkbenchNSTextField, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? 120.0,
            height: context.coordinator.singleLineHeight
        )
    }

    static func dismantleNSView(_ nsView: PlainWorkbenchNSTextField, coordinator: Coordinator) {
        coordinator.isUpdatingProgrammatically = true
        nsView.onFocusChanged = nil
        nsView.delegate = nil
    }

    func updateNSView(_ nsView: PlainWorkbenchNSTextField, context: Context) {
        context.coordinator.parent = self
        let desiredEnabled = !isDisabled
        if nsView.isEnabled != desiredEnabled {
            context.coordinator.isUpdatingProgrammatically = true
            nsView.isEnabled = desiredEnabled
            context.coordinator.isUpdatingProgrammatically = false
        }
        if context.coordinator.lastAppliedAccessibilityLabel != accessibilityLabelText {
            nsView.setAccessibilityLabel(accessibilityLabelText)
            context.coordinator.lastAppliedAccessibilityLabel = accessibilityLabelText
        }

        let caretRequested = (applyCaretToken != context.coordinator.lastAppliedCaretToken)
        let editor = nsView.currentEditor() as? NSTextView
        if !(editor?.hasMarkedText() ?? false), (nsView.stringValue != text || caretRequested) {
            context.coordinator.isUpdatingProgrammatically = true
            nsView.stringValue = text
            let maxLoc = (text as NSString).length
            let targetLoc = caretRequested
                ? max(0, min(maxLoc, applyCaretUTF16 ?? maxLoc))
                : maxLoc
            if let activeEditor = editor {
                if activeEditor.string != text {
                    activeEditor.string = text
                }
                activeEditor.setSelectedRange(NSRange(location: targetLoc, length: 0))
            } else if caretRequested, !isDisabled {
                let requestedCaretToken = applyCaretToken
                let desiredText = text
                let coordinator = context.coordinator
                DispatchQueue.main.async { [weak nsView, weak coordinator] in
                    guard let tf = nsView,
                          let coordinator,
                          coordinator.lastAppliedCaretToken == requestedCaretToken,
                          !tf.isHidden,
                          tf.isEnabled,
                          let win = tf.window else {
                        return
                    }
                    if tf.currentEditor() == nil {
                        win.makeFirstResponder(tf)
                    }
                    if let activeEditor = tf.currentEditor() as? NSTextView {
                        if activeEditor.string != desiredText {
                            activeEditor.string = desiredText
                        }
                        let clampedLoc = max(0, min((desiredText as NSString).length, targetLoc))
                        activeEditor.setSelectedRange(NSRange(location: clampedLoc, length: 0))
                    }
                }
            }
            if caretRequested {
                context.coordinator.lastAppliedCaretToken = applyCaretToken
            }
            context.coordinator.isUpdatingProgrammatically = false
        }

        if shouldRequestFocus && !isDisabled && context.coordinator.lastAppliedFocusToken != focusToken {
            let requestedToken = focusToken
            context.coordinator.lastAppliedFocusToken = requestedToken
            focusAndSelect(nsView, coordinator: context.coordinator, requestedToken: requestedToken)
        }
    }

    private func focusAndSelect(_ textField: PlainWorkbenchNSTextField, coordinator: Coordinator, requestedToken: Int) {
        // Always defer `makeFirstResponder` / `selectText` out of SwiftUI's `updateNSView` AttributeGraph pass
        // so synchronous `becomeFirstResponder` / `controlTextDidEndEditing` callbacks never create a state/layout cycle.
        DispatchQueue.main.async { [weak textField, weak coordinator] in
            guard let tf = textField,
                  let coordinator,
                  coordinator.lastAppliedFocusToken == requestedToken,
                  coordinator.parent.shouldRequestFocus,
                  !tf.isHidden,
                  tf.isEnabled,
                  let win = tf.window else {
                return
            }
            if tf.currentEditor() == nil {
                win.makeFirstResponder(tf)
            }
            tf.selectText(nil)
        }
    }
}
